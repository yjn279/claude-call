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
        #expect(watch.captions.contains { $0.0 == .user && $0.1.contains("テスト") })
    }
}
