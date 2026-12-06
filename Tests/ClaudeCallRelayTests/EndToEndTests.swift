import ClaudeCallKit
import Foundation
import Testing

@testable import ClaudeCallRelay

/// 実際のチャネル（子プロセス）と実際のフック（子プロセス）を、偽の Watch と偽の MCP クライアントでつなぐ。
/// 認識は差し替え（文字の出来事を直接入れる）。ただし合成音声による実際の認識の往復を 1 本含む。
@Suite("EndToEndTests", .serialized)
struct EndToEndTests {
    private func setUp(harness: RelayHarness? = nil) throws -> (RelayHarness, FakeMCPClient) {
        let harness = try harness ?? RelayHarness()
        let client = try FakeMCPClient(home: harness.paths.home)
        _ = try client.initialize()
        #expect(eventually { harness.registry.sessionInfos().count == 1 })
        return (harness, client)
    }

    private func hook(_ harness: RelayHarness, _ json: String) throws {
        let result = try runHook(home: harness.paths.home, input: json)
        #expect(result.status == 0, "\(result.stderr)")
    }

    private func nextMethod(_ client: FakeMCPClient) -> (method: String?, params: [String: Any]) {
        let message = client.readMessage()
        return (message?["method"] as? String, message?["params"] as? [String: Any] ?? [:])
    }

    @Test func 通話開始でプロジェクト名を読み上げる() throws {
        let (harness, client) = try setUp()
        defer { client.terminate() }
        let watch = try harness.watch()
        #expect(eventually { harness.fakeSynthesizer.spoken == ["app"] })
        #expect(eventually { watch.speechChunks == 1 })
    }

    @Test func 通話中_待機中は発話を送り応答を読み上げる() throws {
        let (harness, client) = try setUp()
        defer { client.terminate() }
        let watch = try harness.watch()
        #expect(eventually { watch.speechChunks == 1 })

        harness.recognizer!.emit(.utterance("今日の天気は"))
        let (method, params) = nextMethod(client)
        #expect(method == "notifications/claude/channel")
        #expect(params["content"] as? String == "今日の天気は")
        #expect(eventually { watch.captions.contains { $0 == (.user, "今日の天気は") } })
        #expect(eventually { watch.tones >= 2 })  // 送信後は待機音

        try hook(harness, #"{"hook_event_name":"UserPromptSubmit"}"#)
        try hook(harness, #"{"hook_event_name":"Stop","last_assistant_message":"晴れです。"}"#)
        #expect(eventually { harness.fakeSynthesizer.spoken.last == "晴れです。" })
        #expect(eventually { watch.captions.contains { $0 == (.claude, "晴れです。") } })
        usleep(200_000)
        let tones = watch.tones
        usleep(300_000)
        #expect(watch.tones == tones)  // 応答で待機音が止まる
    }

    @Test func 通話中_作業中は告げて待機音を流しターンの後に答える() throws {
        let (harness, client) = try setUp()
        defer { client.terminate() }
        try hook(harness, #"{"hook_event_name":"UserPromptSubmit"}"#)
        let watch = try harness.watch()
        #expect(eventually { harness.fakeSynthesizer.spoken == ["app", "作業中です"] })
        #expect(eventually { watch.tones >= 2 })

        harness.recognizer!.emit(.utterance("ついでに"))
        #expect(nextMethod(client).params["content"] as? String == "ついでに")
        #expect(eventually { harness.fakeSynthesizer.spoken.last == "作業が終わったら伝えます" })

        try hook(harness, #"{"hook_event_name":"Stop","last_assistant_message":"1 件目です"}"#)
        try hook(harness, #"{"hook_event_name":"Stop","last_assistant_message":"2 件目です"}"#)
        #expect(eventually { Array(harness.fakeSynthesizer.spoken.suffix(2)) == ["1 件目です", "2 件目です"] })
    }

    @Test func 通話中_許可依頼は読み上げてボタンの答えを1回だけ返す() throws {
        let (harness, client) = try setUp()
        defer { client.terminate() }
        let watch = try harness.watch()
        #expect(eventually { watch.speechChunks == 1 })

        try client.send([
            "jsonrpc": "2.0", "method": "notifications/claude/channel/permission_request",
            "params": ["request_id": "abcde", "tool_name": "Bash", "description": "ls を実行", "input_preview": "ls"],
        ])
        #expect(eventually { harness.fakeSynthesizer.spoken.last == "許可の依頼です。Bash。ls を実行" })
        #expect(eventually { watch.texts.contains(.permission(requestId: "abcde", toolName: "Bash", description: "ls を実行", inputPreview: "ls")) })
        #expect(try harness.onlySession().permissions.count == 1)

        watch.send(.permissionDecision(requestId: "abcde", behavior: .allow))
        let (method, params) = nextMethod(client)
        #expect(method == "notifications/claude/channel/permission")
        #expect(params["request_id"] as? String == "abcde" && params["behavior"] as? String == "allow")
        #expect(eventually { (try? harness.onlySession().permissions.isEmpty) == true })
        watch.send(.permissionDecision(requestId: "abcde", behavior: .allow))
        usleep(500_000)
        #expect(try harness.onlySession().permissions.isEmpty)
    }

    @Test func 読み上げ中に話し始めるとflushが届く() throws {
        let synthesizer = FakeSynthesizer()
        synthesizer.gate.set(false)
        let (harness, client) = try setUp(harness: RelayHarness(synthesizer: synthesizer))
        defer { client.terminate() }
        let watch = try harness.watch()
        #expect(eventually { synthesizer.spoken == ["app"] })
        harness.recognizer!.emit(.speechStarted)
        #expect(eventually { watch.texts == [.flush] })
        synthesizer.gate.set(true)
        usleep(400_000)
        #expect(watch.speechChunks == 0)
    }

    @Test func 通話を切ると認識途中の発話を送りセッションは続く() throws {
        let (harness, client) = try setUp()
        defer { client.terminate() }
        harness.recognizer!.rest = "切る直前の発話"
        let watch = try harness.watch()
        #expect(eventually { watch.speechChunks == 1 })
        watch.hangUp()
        #expect(nextMethod(client).params["content"] as? String == "切る直前の発話")
        #expect(eventually { harness.runtime.gateway.claimCall() })
        #expect(harness.registry.sessionInfos().count == 1)
        try hook(harness, #"{"hook_event_name":"Stop","last_assistant_message":"通話後の応答"}"#)  // 通話なしでも失敗しない
    }

    @Test func セッションが終わると通話が閉じる() throws {
        let (harness, client) = try setUp()
        let watch = try harness.watch()
        #expect(eventually { watch.speechChunks == 1 })
        client.terminate()
        #expect(eventually { watch.closed })
        #expect(watch.closeReason == "セッションが終了しました")
        #expect(eventually { harness.registry.sessionInfos().isEmpty })
    }

    private func askUserQuestion(_ harness: RelayHarness) throws -> (status: Int32, stdout: String) {
        let result = try runHook(home: harness.paths.home, input: #"{"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion"}"#)
        #expect(result.status == 0, "\(result.stderr)")
        return (result.status, result.stdout)
    }

    private func requestPermission(_ harness: RelayHarness, _ client: FakeMCPClient, id: String = "abcde") throws {
        try client.send([
            "jsonrpc": "2.0", "method": "notifications/claude/channel/permission_request",
            "params": ["request_id": id, "tool_name": "Bash", "description": "ls を実行", "input_preview": "ls"],
        ])
        #expect(eventually { (try? harness.onlySession().permissions.count) == 1 })
    }

    @Test func 通話なし_PCの前_応答は捨て許可依頼は保留し着信せずAskUserQuestionは通常どおり() throws {
        let (harness, client) = try setUp()
        defer { client.terminate() }
        try hook(harness, #"{"hook_event_name":"Stop","last_assistant_message":"PCの前の応答"}"#)
        try requestPermission(harness, client)
        harness.runtime.switchboard.tick()
        usleep(200_000)
        #expect(harness.ringer.rung.isEmpty)
        #expect(try askUserQuestion(harness).stdout.isEmpty)
        _ = try harness.watch()
        #expect(eventually { harness.fakeSynthesizer.spoken.count == 2 })
        #expect(harness.fakeSynthesizer.spoken == ["app", "許可の依頼です。Bash。ls を実行"])  // 捨てた応答は読まれない
    }

    @Test func 通話なし_離席中_応答を保留して相手名で鳴らしAskUserQuestionを拒否する() throws {
        let (harness, client) = try setUp()
        defer { client.terminate() }
        harness.activity.idle.set(300)
        try hook(harness, #"{"hook_event_name":"Stop","last_assistant_message":"離席中の応答"}"#)
        #expect(eventually { harness.ringer.rung.count == 1 })
        let session = try harness.onlySession()
        #expect(harness.ringer.rung[0] == VoIPPushPayload(session: session.id, project: "app"))
        let answer = try askUserQuestion(harness)
        #expect(answer.stdout.contains("\"permissionDecision\":\"deny\""))
        #expect(answer.stdout.contains("文章で質問"))
    }

    @Test func 呼び出し中_届いた項目は保留に加わり通話開始で古い順に全部読む() throws {
        let (harness, client) = try setUp()
        defer { client.terminate() }
        harness.activity.idle.set(300)
        try hook(harness, #"{"hook_event_name":"Stop","last_assistant_message":"一件目"}"#)
        #expect(eventually { harness.ringer.rung.count == 1 })
        try hook(harness, #"{"hook_event_name":"Stop","last_assistant_message":"二件目"}"#)
        try requestPermission(harness, client)
        harness.runtime.switchboard.tick()
        usleep(200_000)
        #expect(harness.ringer.rung.count == 1)  // 60 秒たっていない
        let watch = try harness.watch()
        #expect(eventually { harness.fakeSynthesizer.spoken.count == 4 })
        #expect(harness.fakeSynthesizer.spoken == ["app", "一件目", "二件目", "許可の依頼です。Bash。ls を実行"])
        #expect(eventually { watch.captions.filter { $0.0 == .claude }.map(\.1) == ["一件目", "二件目"] })
        // 読んだ応答は保留から消える。切って次に通話しても読まれない。
        watch.hangUp()
        #expect(eventually { harness.runtime.gateway.claimCall() })
        harness.runtime.gateway.releaseCall()
    }

    @Test func 通話中_別のセッションの出来事は短く告げ通話の後に鳴らさない() throws {
        let (harness, client) = try setUp()
        defer { client.terminate() }
        let other = try FakeChannel(socketPath: harness.paths.socket.path)
        defer { other.close() }
        #expect(try other.register(pid: 999_001, directory: "/work/other").type == .ok)
        #expect(eventually { harness.registry.sessionInfos().count == 2 })
        let watch = try FakeWatch(port: harness.runtime.port, token: harness.token,
                                  session: try #require(harness.registry.session(matchingAncestors: [getpid()])).id)
        #expect(eventually { harness.fakeSynthesizer.spoken == ["app"] })

        harness.activity.idle.set(300)
        var stop = LocalMessage(.hook)
        stop.ancestors = [999_001]
        stop.event = "Stop"
        stop.message = "別のセッションの本文"
        #expect(try other.request(stop).type == .ok)
        #expect(eventually { harness.fakeSynthesizer.spoken.last == "otherから通知があります" })
        #expect(!harness.fakeSynthesizer.spoken.contains { $0.contains("本文") })

        watch.hangUp()
        #expect(eventually { harness.runtime.gateway.claimCall() })
        harness.clock.advance(100)
        harness.runtime.switchboard.tick()
        usleep(200_000)
        #expect(harness.ringer.rung.isEmpty)  // 通知済み
    }

    @Test func PCを離れて間もなく通話し切った後に応答が届くと鳴らしAskUserQuestionも拒否する() throws {
        let (harness, client) = try setUp()
        defer { client.terminate() }
        harness.activity.idle.set(10)  // 10 秒前に操作した。離席の時間には届かない
        let watch = try harness.watch()
        #expect(eventually { watch.speechChunks == 1 })
        watch.hangUp()
        #expect(eventually { harness.runtime.gateway.claimCall() })
        harness.runtime.gateway.releaseCall()
        harness.clock.advance(5)
        harness.activity.idle.set(15)  // 通話の後に Mac を操作していない
        try hook(harness, #"{"hook_event_name":"Stop","last_assistant_message":"通話の後の応答"}"#)
        #expect(eventually { harness.ringer.rung.count == 1 })
        #expect(try askUserQuestion(harness).stdout.contains("deny"))
    }

    @Test(.timeLimit(.minutes(2)))
    func 合成音声の実際の認識の往復で入力を終えずに発話が届く() async throws {
        let synthesizer = try SpeechSynthesizer()
        let harness = try RelayHarness(recognizer: nil, synthesizer: synthesizer,
                                       makeRecognizer: { try await SpeechRecognizer() })
        let (_, client) = try setUp(harness: harness)
        defer { client.terminate() }
        let watch = try harness.watch()
        let speech = try await synthesizer.synthesize("こんにちは、これはテストです")
        let chunk = 3_200  // 100 ms
        let feeder = Task {
            for source in [speech, Data(count: chunk * 100)] {  // 発話のあと 10 秒の無音。通話は開いたまま
                var offset = 0
                while offset < source.count, !Task.isCancelled {
                    let end = min(offset + chunk, source.count)
                    watch.send(audio: source.subdata(in: offset..<end))
                    offset = end
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
        defer { feeder.cancel() }
        var heard: String?
        for _ in 0..<4 where heard == nil {
            let (method, params) = nextMethod(client)
            if method == "notifications/claude/channel" { heard = params["content"] as? String }
        }
        #expect(heard?.contains("テスト") == true)
        #expect(!watch.closed)
        // 字幕（Watch への WebSocket）と発話（チャネル）は別の経路なので、字幕は届くのを待つ。
        #expect(eventually { watch.captions.contains { $0.0 == .user && $0.1.contains("テスト") } })
    }

    @Test(.timeLimit(.minutes(1)))
    func 音声を一度も送らずに切っても通話が終わる() throws {
        let harness = try RelayHarness(recognizer: nil, synthesizer: FakeSynthesizer(),
                                       makeRecognizer: { try await SpeechRecognizer() })
        let (_, client) = try setUp(harness: harness)
        defer { client.terminate() }
        let watch = try harness.watch()
        #expect(eventually { watch.speechChunks == 1 })  // 通話が始まり、挨拶が届いた
        let session = try harness.onlySession().id
        #expect(harness.runtime.switchboard.shouldDenyQuestion(session: session))  // 在席中なので、通話中だけが拒否の理由になる
        watch.hangUp()
        #expect(eventually { !harness.runtime.switchboard.shouldDenyQuestion(session: session) })
    }
}
