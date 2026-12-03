import Foundation
import Testing

@testable import ClaudeCallRelay

/// 子プロセスの標準入力へ書くテストが、相手の終了で SIGPIPE を受けて落ちないようにする（プロセスで 1 回）。
let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

/// 短い一時ディレクトリを HOME に見立てた設定の置き場所（Unix ソケットのパスは 104 バイト以内）。
func makeTemporaryPaths() throws -> ConfigPaths {
    _ = ignoreSIGPIPE
    let root = URL(fileURLWithPath: "/tmp/cc.\(UUID().uuidString.prefix(6))", isDirectory: true)
    let paths = ConfigPaths(home: root)
    try FileManager.default.createDirectory(at: paths.directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    return paths
}

/// 偽のチャネル。中継の Unix ソケットへ接続し、1 件ずつ送って 1 件の返事を読む。
final class FakeChannel {
    let fd: Int32
    private var buffer = Data()

    init(socketPath: String) throws { fd = try UnixSocket.connect(path: socketPath) }

    func request(_ message: LocalMessage) throws -> LocalMessage {
        let line = try message.line()
        precondition(UnixSocket.writeAll(fd, line))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let reply = try #require(UnixSocket.readLine(fd, buffer: &buffer, maxBytes: LocalConnection.maxLineBytes))
        return try JSONDecoder().decode(LocalMessage.self, from: reply)
    }

    func register(pid: Int32, directory: String) throws -> LocalMessage {
        var message = LocalMessage(.register)
        message.pid = pid
        message.projectDirectory = directory
        return try request(message)
    }

    func close() { Darwin.close(fd) }
}

/// 条件が満たされるまで待つ（最大 5 秒）。
func eventually(_ condition: () -> Bool) -> Bool {
    for _ in 0..<500 {
        if condition() { return true }
        usleep(10_000)
    }
    return condition()
}
