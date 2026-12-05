import ClaudeCallKit
import Foundation
import Testing

@testable import ClaudeCallRelay

@Suite("SpeechTests")
struct SpeechTests {
    private let t0 = Date(timeIntervalSince1970: 1_000)

    // MARK: 区切りの状態機械

    @Test func 最初の空でない結果が話し始めになる() {
        var s = UtteranceSegmenter()
        let r1 = s.update(text: "", at: t0)
        #expect(!r1)
        let r2 = s.update(text: "  ", at: t0)
        #expect(!r2)
        let r3 = s.update(text: "こん", at: t0)
        #expect(r3)
        let r4 = s.update(text: "こんにちは", at: t0 + 0.2)
        #expect(!r4)
    }

    @Test func 最後の変化から1秒たつと発話になる() {
        var s = UtteranceSegmenter()
        _ = s.update(text: "こん", at: t0)
        _ = s.update(text: "こんにちは", at: t0 + 0.5)
        let r5 = s.poll(at: t0 + 1.4)
        #expect(r5 == nil)
        let r6 = s.poll(at: t0 + 1.5)
        #expect(r6 == "こんにちは")
        let r7 = s.poll(at: t0 + 5)
        #expect(r7 == nil)
    }

    @Test func 同じ結果の再通知は無音の計時を延ばさない() {
        var s = UtteranceSegmenter()
        _ = s.update(text: "はい", at: t0)
        let r8 = s.update(text: "はい", at: t0 + 0.9)
        #expect(!r8)
        let r9 = s.poll(at: t0 + 1.0)
        #expect(r9 == "はい")
    }

    @Test func 確定後の次の発話は新しい話し始めになる() {
        var s = UtteranceSegmenter()
        _ = s.update(text: "一つ目", at: t0)
        let r10 = s.poll(at: t0 + 1)
        #expect(r10 == "一つ目")
        let r11 = s.update(text: "二つ目", at: t0 + 2)
        #expect(r11)
        let r12 = s.poll(at: t0 + 3)
        #expect(r12 == "二つ目")
    }

    @Test func 通話の終了で認識途中の発話を確定する() {
        var s = UtteranceSegmenter()
        let r13 = s.finish()
        #expect(r13 == nil)
        _ = s.update(text: "途中", at: t0)
        let r14 = s.finish()
        #expect(r14 == "途中")
        let r15 = s.finish()
        #expect(r15 == nil)
    }

    // MARK: 読み上げ文の整形

    @Test func コードブロックを省略に置き換える() {
        let out = SpeechText.format("実行します。\n```swift\nprint(1)\n```\n終わりです。")
        #expect(out == "実行します。\n（コードは省略）\n終わりです。")
    }

    @Test func 閉じていないコードブロックも省略する() {
        #expect(SpeechText.format("先に\n```\nlet a = 1") == "先に\n（コードは省略）")
    }

    @Test func インラインコードの記号を除く() {
        #expect(SpeechText.format("`swift build` を実行") == "swift build を実行")
    }

    @Test func URLを置き換える() {
        #expect(SpeechText.format("詳細は https://example.com/a?b=1 を参照") == "詳細は （URL） を参照")
        #expect(SpeechText.format("[docs](https://example.com/x)") == "docs")
    }

    @Test func 見出しと箇条書きと強調の記号を除く() {
        let out = SpeechText.format("## 結果\n- **成功** しました\n* *注意* が必要\n+ 次へ")
        #expect(out == "結果\n成功 しました\n注意 が必要\n次へ")
    }

    @Test func 表の記号を除く() {
        let out = SpeechText.format("| 名前 | 値 |\n| --- | --- |\n| a | 1 |")
        #expect(out == "名前、値\na、1")
    }

    @Test func 空の本文は読み上げない() {
        #expect(SpeechText.format("") == "")
        #expect(SpeechText.format("  \n\n ") == "")
        #expect(SpeechText.format("```\n```") == "（コードは省略）")
    }

    // MARK: 待機音

    @Test func 待機音は短く小さい通話音声() {
        let data = WaitTone.pcm
        #expect(data.count == 4_800)
        let peak = (0..<data.count / 2).map { i in
            abs(Int(Int16(bitPattern: UInt16(data[2 * i]) | UInt16(data[2 * i + 1]) << 8)))
        }.max()!
        #expect(peak > 0 && peak < Int(Int16.max) / 5)
    }

    // MARK: 合成と認識（実際のモデルを使う）

    @Test func 合成した音声は通話音声の形式になる() async throws {
        let pcm = try await SpeechSynthesizer().synthesize("こんにちは")
        #expect(pcm.count > 16_000 && pcm.count % 2 == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func 入力を終えなくても無音で区切られて発話が出る() async throws {
        let speech = try await SpeechSynthesizer().synthesize("こんにちは、これはテストです")
        let recognizer = try await SpeechRecognizer()
        let chunk = 3_200  // 100 ms
        let silence = Data(count: chunk * 50)  // 5 秒
        let feeder = Task {
            for source in [speech, silence] {
                var offset = 0
                while offset < source.count {
                    let end = min(offset + chunk, source.count)
                    try await recognizer.append(source.subdata(in: offset..<end))
                    offset = end
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
        }
        var started = false
        var heard: String?
        for await event in recognizer.events {
            switch event {
            case .speechStarted: started = true
            case let .utterance(text): heard = text
            }
            if heard != nil { break }
        }
        feeder.cancel()
        #expect(started)
        #expect(heard?.contains("テスト") == true)
        _ = try await recognizer.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func 無音だけでは発話も話し始めも出ない() async throws {
        let recognizer = try await SpeechRecognizer()
        let chunk = 3_200  // 100 ms
        for _ in 0..<200 {  // 20 秒
            try await recognizer.append(Data(count: chunk))
            try await Task.sleep(for: .milliseconds(100))
        }
        let rest = try await recognizer.finish()
        var events: [UtteranceEvent] = []
        for await event in recognizer.events { events.append(event) }
        #expect(events.isEmpty)
        #expect(rest == nil)
    }
}
