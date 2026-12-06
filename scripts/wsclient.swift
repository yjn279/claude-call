// Watch の代わりに中継へ WebSocket でつなぐ、Mac 用の試験クライアント（Watch アプリと同じ URLSession を使う）。
// 使い方: wsclient <talk|hangup> <プロジェクト名> <発話の WAV（16 kHz・モノラル・16bit）>
// 環境変数: CC_HOST（公開ホスト名）、CC_TOKEN（アクセス用のトークン）。結果は標準出力に出し、失敗なら終了コード 1。
import Foundation

let env = ProcessInfo.processInfo.environment
let args = CommandLine.arguments
guard args.count >= 3, let host = env["CC_HOST"], let token = env["CC_TOKEN"] else {
    FileHandle.standardError.write(Data("usage: CC_HOST=… CC_TOKEN=… wsclient <talk|hangup> <project> [speech.wav]\n".utf8))
    exit(2)
}
let mode = args[1], project = args[2]

func fail(_ message: String) -> Never {
    print("FAIL: \(message)")
    exit(1)
}

func request(_ path: String, scheme: String, query: [URLQueryItem] = []) -> URLRequest {
    var c = URLComponents()
    c.scheme = scheme; c.host = host; c.path = path
    c.queryItems = query.isEmpty ? nil : query
    var r = URLRequest(url: c.url!)
    r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    return r
}

struct Info: Decodable { var id: String; var project: String }
let (listData, _) = try await URLSession.shared.data(for: request("/sessions", scheme: "https"))
guard let session = try JSONDecoder().decode([Info].self, from: listData).first(where: { $0.project == project }) else {
    fail("セッション \(project) が一覧にありません")
}

let task = URLSession.shared.webSocketTask(with: request("/call", scheme: "wss", query: [URLQueryItem(name: "session", value: session.id)]))
task.maximumMessageSize = 1 << 20
task.resume()

final class State: @unchecked Sendable {
    let lock = NSLock()
    var bytes = 0, bytesAtClaudeCaption: Int?, userCaption: String?, claudeCaption: String?, closed = false
}
let state = State()
Task {
    do {
        while true {
            switch try await task.receive() {
            case let .data(d): state.lock.withLock { state.bytes += d.count }
            case let .string(s):
                guard let o = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any],
                      o["type"] as? String == "caption", let text = o["text"] as? String else { continue }
                state.lock.withLock {
                    if o["speaker"] as? String == "user" { state.userCaption = text }
                    else if state.claudeCaption == nil { state.claudeCaption = text; state.bytesAtClaudeCaption = state.bytes }
                }
            @unknown default: break
            }
        }
    } catch { state.lock.withLock { state.closed = true } }
}

func wait(_ seconds: Double, until condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if condition() { return true }; try? await Task.sleep(for: .milliseconds(100)) }
    return condition()
}

if mode == "hangup" {
    // 音声を一度も送らずに切る。
    guard await wait(10, until: { state.lock.withLock { state.bytes > 0 } }) else { fail("挨拶の音声が届きません") }
    task.cancel(with: .normalClosure, reason: nil)
    print("PASS: 音声なしで切断しました")
    exit(0)
}

// 発話の WAV から PCM を取り出す（"data" チャンクの中身）。
let wav = try Data(contentsOf: URL(fileURLWithPath: args[3]))
guard let marker = wav.range(of: Data("data".utf8)) else { fail("WAV に data チャンクがありません") }
let pcm = wav.subdata(in: (marker.upperBound + 4)..<wav.count)

guard await wait(15, until: { state.lock.withLock { state.bytes > 0 } }) else { fail("挨拶の音声が届きません") }
// 挨拶が読み上げられ終わるまで待つ（音声が 1.5 秒途切れたら終わりとみなす）。
var last = -1
while true {
    let now = state.lock.withLock { state.bytes }
    if now == last { break }
    last = now
    try? await Task.sleep(for: .milliseconds(1500))
}
var offset = 0
while offset < pcm.count {
    let end = min(offset + 3200, pcm.count)
    try await task.send(.data(pcm.subdata(in: offset..<end)))
    offset = end
    try await Task.sleep(for: .milliseconds(100))
}
for _ in 0..<25 { try await task.send(.data(Data(count: 3200))); try await Task.sleep(for: .milliseconds(100)) }

guard await wait(20, until: { state.lock.withLock { state.userCaption != nil } }) else { fail("発話が認識されません") }
let heard = state.lock.withLock { state.userCaption! }
print("認識: \(heard)")
guard await wait(120, until: { state.lock.withLock { state.claudeCaption != nil } }) else { fail("Claude の応答の字幕が届きません") }
print("応答の字幕: \(state.lock.withLock { state.claudeCaption! }.prefix(60))")
let atCaption = state.lock.withLock { state.bytesAtClaudeCaption! }
guard await wait(30, until: { state.lock.withLock { state.bytes } > atCaption }) else { fail("応答の音声が届きません") }
task.cancel(with: .normalClosure, reason: nil)
print("PASS: 発話の認識、応答の字幕、応答の音声")
