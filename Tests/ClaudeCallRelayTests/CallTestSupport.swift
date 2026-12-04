import ClaudeCallKit
import Foundation
import Testing

@testable import ClaudeCallRelay

/// 差し替えの認識器。発話の出来事は `emit` で直接入れる。
final class FakeRecognizer: CallRecognizer, @unchecked Sendable {
    let events: AsyncStream<UtteranceEvent>
    private let continuation: AsyncStream<UtteranceEvent>.Continuation
    private let appendedData = Locked<[Data]>([])
    var rest: String?

    init() { (events, continuation) = AsyncStream<UtteranceEvent>.makeStream() }

    var appended: [Data] { appendedData.get() }
    func emit(_ event: UtteranceEvent) { continuation.yield(event) }
    func append(_ data: Data) async throws { appendedData.set(appendedData.get() + [data]) }
    func finish() async throws -> String? {
        continuation.finish()
        return rest
    }
}

/// 差し替えの合成器。読み上げた文を記録し、`gate` が閉じている間は待たせる。
final class FakeSynthesizer: CallSynthesizer, @unchecked Sendable {
    static let pcm = Data(repeating: 0x11, count: 4_000)
    private let spokenTexts = Locked<[String]>([])
    let gate = Locked(true)

    var spoken: [String] { spokenTexts.get() }

    func synthesize(_ text: String) async throws -> Data {
        spokenTexts.set(spokenTexts.get() + [text])
        while !gate.get() { try await Task.sleep(for: .milliseconds(10)) }
        return Self.pcm
    }
}

/// 偽の Watch。URLSessionWebSocketTask で中継の `/call` につなぐ。
final class FakeWatch: @unchecked Sendable {
    private struct State {
        var texts: [RelayMessage] = []
        var binaries: [Data] = []
        var closed = false
        var closeReason: String?
    }

    private let task: URLSessionWebSocketTask
    private let state = Locked(State())

    init(port: UInt16, token: String, session: String) {
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/call?session=\(session)")!)
        request.setValue(Wire.authorizationHeader(token: token), forHTTPHeaderField: "Authorization")
        task = URLSession.shared.webSocketTask(with: request)
        task.resume()
        Task { [task, state] in
            while true {
                do {
                    switch try await task.receive() {
                    case let .string(text):
                        if let message = try? JSONDecoder().decode(RelayMessage.self, from: Data(text.utf8)) {
                            state.update { $0.texts.append(message) }
                        }
                    case let .data(data):
                        state.update { $0.binaries.append(data) }
                    @unknown default: break
                    }
                } catch {
                    state.update {
                        $0.closed = true
                        $0.closeReason = task.closeReason.map { String(decoding: $0, as: UTF8.self) }
                    }
                    return
                }
            }
        }
    }

    var texts: [RelayMessage] { state.get().texts }
    var binaries: [Data] { state.get().binaries }
    var closed: Bool { state.get().closed }
    var closeReason: String? { state.get().closeReason }
    /// 読み上げの音声（待機音を除く）の受信数。
    var speechChunks: Int { binaries.filter { $0 == FakeSynthesizer.pcm }.count }
    var tones: Int { binaries.filter { $0 == WaitTone.pcm }.count }
    var captions: [(Speaker, String)] {
        texts.compactMap { if case let .caption(speaker, text) = $0 { (speaker, text) } else { nil } }
    }

    func send(_ message: WatchMessage) {
        let text = String(decoding: try! JSONEncoder().encode(message), as: UTF8.self)
        task.send(.string(text)) { _ in }
    }

    func send(audio: Data) { task.send(.data(audio)) { _ in } }
    func hangUp() { task.cancel(with: .normalClosure, reason: nil) }
}

extension Locked {
    func update(_ change: (inout Value) -> Void) {
        var value = get()
        change(&value)
        set(value)
    }
}

/// 差し替えの離席の材料。初期値は PC の前（操作した直後）。
final class FakeActivity: MacActivity, @unchecked Sendable {
    let idle = Locked<TimeInterval>(0)
    let locked = Locked(false)
    func idleSeconds() -> TimeInterval { idle.get() }
    func isScreenLocked() -> Bool { locked.get() }
}

/// 差し替えの着信の送信部。鳴らした相手を記録する。
final class FakeRinger: Ringer, @unchecked Sendable {
    private let payloads = Locked<[VoIPPushPayload]>([])
    var rung: [VoIPPushPayload] { payloads.get() }
    func ring(_ payload: VoIPPushPayload) async throws { payloads.update { $0.append(payload) } }
}

/// 差し替えの時計。
final class FakeClock: @unchecked Sendable {
    let time = Locked(Date(timeIntervalSince1970: 1_000_000))
    func now() -> Date { time.get() }
    func advance(_ seconds: TimeInterval) { time.update { $0.addTimeInterval(seconds) } }
}

/// 中継の部品を一時ディレクトリと空きポートで動かす。
final class RelayHarness {
    let paths: ConfigPaths
    let token = String(repeating: "cd", count: 32)
    let recognizer: FakeRecognizer?
    let synthesizer: CallSynthesizer
    let runtime: RelayRuntime
    let activity = FakeActivity()
    let ringer = FakeRinger()
    let clock = FakeClock()

    init(recognizer: FakeRecognizer? = FakeRecognizer(), synthesizer: CallSynthesizer = FakeSynthesizer(),
         toneInterval: TimeInterval = 0.05, makeRecognizer: (@Sendable () async throws -> CallRecognizer)? = nil) throws
    {
        paths = try makeTemporaryPaths()
        self.recognizer = recognizer
        self.synthesizer = synthesizer
        let config = Config(host: "h.example.invalid", port: 0, token: token, idleSeconds: 120, teamId: "T",
                            keyId: "K", bundleId: "b", apnsEnvironment: .development)
        let make: @Sendable () async throws -> CallRecognizer = makeRecognizer ?? { recognizer! }
        let clock = clock
        runtime = try RelayRuntime(config: config, paths: paths, synthesizer: synthesizer, activity: activity,
                                   ringer: ringer, pollInterval: 3600, now: { clock.now() },
                                   toneInterval: toneInterval, makeRecognizer: make)
    }

    deinit { runtime.stop() }

    var registry: SessionRegistry { runtime.registry }
    var fakeSynthesizer: FakeSynthesizer { synthesizer as! FakeSynthesizer }

    /// 最初のセッション（1 つだけ登録されている前提）。
    func onlySession() throws -> SessionRegistry.Session {
        #expect(eventually { registry.sessionInfos().count == 1 })
        return try #require(registry.session(id: registry.sessionInfos()[0].id))
    }

    func watch() throws -> FakeWatch {
        FakeWatch(port: runtime.port, token: token, session: try onlySession().id)
    }

    /// 内部の口へ、フックと同じ形の出来事を送る（祖先はこのテストのプロセス）。
    func hook(_ event: String, message: String? = nil) throws {
        let channel = try FakeChannel(socketPath: paths.socket.path)
        defer { channel.close() }
        var hook = LocalMessage(.hook)
        hook.ancestors = [getpid()]
        hook.event = event
        hook.message = message
        #expect(try channel.request(hook).type == .ok)
    }
}

extension FakeChannel {
    /// 中継から押し込まれた 1 行を読む（5 秒以内に来なければ nil）。
    func readPush(seconds: Int = 5) -> LocalMessage? {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard let line = UnixSocket.readLine(fd, buffer: &buffer, maxBytes: LocalConnection.maxLineBytes) else { return nil }
        return try? JSONDecoder().decode(LocalMessage.self, from: line)
    }
}
