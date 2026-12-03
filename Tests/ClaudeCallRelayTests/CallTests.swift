import ClaudeCallKit
import Foundation
import Testing

@testable import ClaudeCallRelay

@Suite("CallTests", .serialized)
struct CallTests {
    /// 偽のチャネルを登録した中継。
    private func setUp(
        recognizer: FakeRecognizer = FakeRecognizer(), synthesizer: FakeSynthesizer = FakeSynthesizer()
    ) throws -> (RelayHarness, FakeChannel) {
        let harness = try RelayHarness(recognizer: recognizer, synthesizer: synthesizer)
        let channel = try FakeChannel(socketPath: harness.paths.socket.path)
        #expect(try channel.register(pid: getpid(), directory: "/work/app").type == .ok)
        return (harness, channel)
    }

    private func requestPermission(_ channel: FakeChannel, id: String = "abcde") throws {
        var request = LocalMessage(.permissionRequest)
        request.requestId = id
        request.toolName = "Bash"
        request.description = "ファイルを消す"
        request.inputPreview = "rm x"
        #expect(try channel.request(request).type == .ok)
    }

    @Test func 開始時にプロジェクト名を読み上げる() throws {
        let (harness, channel) = try setUp()
        defer { channel.close() }
        let watch = try harness.watch()
        #expect(eventually { harness.fakeSynthesizer.spoken == ["app"] })
        #expect(eventually { watch.speechChunks == 1 })
        #expect(watch.tones == 0)
    }

    @Test func 作業中に開始すると告げて待機音を流す() throws {
        let (harness, channel) = try setUp()
        defer { channel.close() }
        try harness.hook("UserPromptSubmit")
        let watch = try harness.watch()
        #expect(eventually { harness.fakeSynthesizer.spoken == ["app", "作業中です"] })
        #expect(eventually { watch.tones >= 2 })
    }

    @Test func 保留中の許可依頼を開始時に読み上げてボタンを出す() throws {
        let (harness, channel) = try setUp()
        defer { channel.close() }
        try requestPermission(channel)
        let watch = try harness.watch()
        #expect(eventually { harness.fakeSynthesizer.spoken == ["app", "許可の依頼です。Bash。ファイルを消す"] })
        #expect(eventually { watch.texts == [.permission(requestId: "abcde", toolName: "Bash", description: "ファイルを消す", inputPreview: "rm x")] })
    }

    @Test func 発話をチャネルへ送り待機音を流す() throws {
        let recognizer = FakeRecognizer()
        let (harness, channel) = try setUp(recognizer: recognizer)
        defer { channel.close() }
        let watch = try harness.watch()
        #expect(eventually { watch.speechChunks == 1 })
        recognizer.emit(.utterance("こんにちは"))
        let push = try #require(channel.readPush())
        #expect(push.type == .utterance && push.message == "こんにちは")
        #expect(eventually { watch.captions.contains { $0 == (.user, "こんにちは") } })
        #expect(try harness.onlySession().busy)
        #expect(eventually { watch.tones >= 2 })
        #expect(harness.fakeSynthesizer.spoken == ["app"])
    }

    @Test func 作業中の発話はキューに入ることを告げる() throws {
        let recognizer = FakeRecognizer()
        let (harness, channel) = try setUp(recognizer: recognizer)
        defer { channel.close() }
        try harness.hook("UserPromptSubmit")
        _ = try harness.watch()
        recognizer.emit(.utterance("続けて"))
        #expect(channel.readPush()?.message == "続けて")
        #expect(eventually { harness.fakeSynthesizer.spoken.contains("作業が終わったら伝えます") })
    }

    @Test func 応答を整形して読み上げ待機音を止める() throws {
        let recognizer = FakeRecognizer()
        let (harness, channel) = try setUp(recognizer: recognizer)
        defer { channel.close() }
        let watch = try harness.watch()
        recognizer.emit(.utterance("調べて"))
        #expect(eventually { watch.tones >= 2 })
        try harness.hook("Stop", message: "**完了**しました。https://example.com を見て")
        #expect(eventually { harness.fakeSynthesizer.spoken.last == "完了しました。（URL） を見て" })
        #expect(eventually { watch.captions.contains { $0 == (.claude, "完了しました。（URL） を見て") } })
        usleep(200_000)
        let tones = watch.tones
        usleep(400_000)
        #expect(watch.tones == tones)
        #expect(try !harness.onlySession().busy)
    }

    @Test func 空の応答は読み上げない() throws {
        let (harness, channel) = try setUp()
        defer { channel.close() }
        let watch = try harness.watch()
        #expect(eventually { watch.speechChunks == 1 })
        try harness.hook("Stop", message: "  ")
        usleep(300_000)
        #expect(harness.fakeSynthesizer.spoken == ["app"])
    }

    @Test func 通話中の許可依頼は読み上げて答えは1回だけ届く() throws {
        let (harness, channel) = try setUp()
        defer { channel.close() }
        let watch = try harness.watch()
        #expect(eventually { watch.speechChunks == 1 })
        try requestPermission(channel)
        #expect(eventually { harness.fakeSynthesizer.spoken.last == "許可の依頼です。Bash。ファイルを消す" })
        #expect(eventually { !watch.texts.isEmpty })

        watch.send(.permissionDecision(requestId: "zzzzz", behavior: .allow))  // 保留中でない
        watch.send(.permissionDecision(requestId: "abcd1", behavior: .allow))  // 形式違い
        watch.send(.permissionDecision(requestId: "abcde", behavior: .deny))
        watch.send(.permissionDecision(requestId: "abcde", behavior: .allow))  // 2 回目
        let push = try #require(channel.readPush())
        #expect(push.type == .permissionAnswer && push.requestId == "abcde" && push.behavior == "deny")
        #expect(try harness.onlySession().permissions.isEmpty)
        #expect(channel.readPush(seconds: 1) == nil)  // 2 回目や不正な答えは届かない
    }

    @Test func 保留中の許可依頼はStopで閉じる() throws {
        let (harness, channel) = try setUp()
        defer { channel.close() }
        let watch = try harness.watch()
        #expect(eventually { watch.speechChunks == 1 })
        try requestPermission(channel)
        #expect(eventually { watch.texts.count == 1 })
        try harness.hook("Stop", message: "終わり")
        #expect(eventually { watch.texts.contains(.permissionClosed(requestId: "abcde")) })
        #expect(try harness.onlySession().permissions.isEmpty)
    }

    @Test func 話し始めると読み上げを捨ててflushを送る() throws {
        let recognizer = FakeRecognizer()
        let synthesizer = FakeSynthesizer()
        synthesizer.gate.set(false)
        let (harness, channel) = try setUp(recognizer: recognizer, synthesizer: synthesizer)
        defer { channel.close() }
        try harness.hook("UserPromptSubmit")
        let watch = try harness.watch()
        #expect(eventually { synthesizer.spoken == ["app"] })  // 合成の途中
        recognizer.emit(.speechStarted)
        #expect(eventually { watch.texts == [.flush] })
        synthesizer.gate.set(true)
        usleep(500_000)
        #expect(watch.speechChunks == 0)  // 古い読み上げは捨てられた
        #expect(synthesizer.spoken == ["app"])  // 読み上げ待ちの「作業中です」も合成されない
        let tones = watch.tones
        usleep(300_000)
        #expect(watch.tones == tones)  // 待機音も止まる
    }

    @Test func 通話を切ると認識途中の発話を確定して送る() throws {
        let recognizer = FakeRecognizer()
        recognizer.rest = "途中の発話"
        let (harness, channel) = try setUp(recognizer: recognizer)
        defer { channel.close() }
        let watch = try harness.watch()
        #expect(eventually { watch.speechChunks == 1 })
        watch.hangUp()
        let push = try #require(channel.readPush())
        #expect(push.type == .utterance && push.message == "途中の発話")
        #expect(eventually { harness.runtime.gateway.claimCall() })  // 通話の枠が空く
        #expect(harness.registry.sessionInfos().count == 1)  // セッションは続く
        usleep(300_000)
        let tones = watch.tones
        usleep(300_000)
        #expect(watch.tones == tones)
    }

    @Test func 認識途中の発話が無ければ何も送らない() throws {
        let (harness, channel) = try setUp()
        defer { channel.close() }
        let watch = try harness.watch()
        #expect(eventually { watch.speechChunks == 1 })
        watch.hangUp()
        #expect(eventually { harness.runtime.gateway.claimCall() })
        #expect(try !harness.onlySession().busy)
    }

    @Test func セッションが終わると理由を添えて通話を閉じる() throws {
        let (harness, channel) = try setUp()
        let watch = try harness.watch()
        #expect(eventually { watch.speechChunks == 1 })
        channel.close()
        #expect(eventually { watch.closed })
        #expect(watch.closeReason == "セッションが終了しました")
        #expect(eventually { harness.registry.sessionInfos().isEmpty })
    }

    @Test func 音声認識を始められなければ通話を閉じる() throws {
        struct Failure: Error {}
        let harness = try RelayHarness(recognizer: nil, makeRecognizer: { throw Failure() })
        let channel = try FakeChannel(socketPath: harness.paths.socket.path)
        defer { channel.close() }
        #expect(try channel.register(pid: getpid(), directory: "/work/app").type == .ok)
        let watch = try harness.watch()
        #expect(eventually { watch.closed })
        #expect(watch.closeReason == "音声認識を始められません")
        #expect(eventually { harness.runtime.gateway.claimCall() })
    }

    @Test func 上りの音声は認識器へ順に渡す() throws {
        let recognizer = FakeRecognizer()
        let (harness, channel) = try setUp(recognizer: recognizer)
        defer { channel.close() }
        let watch = try harness.watch()
        for i in 0..<20 { watch.send(audio: Data(repeating: UInt8(i), count: 320)) }
        #expect(eventually { recognizer.appended.count == 20 })
        #expect(recognizer.appended.map { $0[0] } == (0..<20).map { UInt8($0) })
    }
}
