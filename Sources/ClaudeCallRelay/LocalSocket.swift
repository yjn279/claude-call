import Foundation

/// チャネル・フックと中継の内部通信（Unix ソケット、改行区切りの JSON）。
struct LocalMessage: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case register
        case permissionRequest
        case hook
        case ok
        case error
        /// 中継からチャネルへ: 発話（message）。
        case utterance
        /// 中継からチャネルへ: 許可の答え（requestId、behavior）。
        case permissionAnswer
        /// 中継からチャネルへ: 同じ PID の新しい登録に置き換えられた。
        case replaced
    }

    var type: Kind
    /// register: 登録する claude の PID。
    var pid: Int32?
    /// register: プロジェクトのディレクトリ。
    var projectDirectory: String?
    /// permissionRequest: request_id、ツール名、説明、入力の抜粋。
    var requestId: String?
    var toolName: String?
    var description: String?
    var inputPreview: String?
    /// permissionAnswer: allow か deny。
    var behavior: String?
    /// hook: 祖先 PID の並び（近い順）、出来事の名前、最後の応答文。
    var ancestors: [Int32]?
    var event: String?
    var message: String?
    /// hook の PreToolUse への返事: allow か deny。
    var decision: String?
    /// error: 理由。deny の理由にも使う。
    var reason: String?

    init(_ type: Kind) { self.type = type }

    static func failure(_ reason: String) -> LocalMessage {
        var message = LocalMessage(.error)
        message.reason = reason
        return message
    }

    static func utterance(_ text: String) -> LocalMessage {
        var message = LocalMessage(.utterance)
        message.message = text
        return message
    }

    static func permissionAnswer(requestId: String, behavior: String) -> LocalMessage {
        var message = LocalMessage(.permissionAnswer)
        message.requestId = requestId
        message.behavior = behavior
        return message
    }

    /// 1 行分（末尾の改行を含む）。
    func line() throws -> Data {
        try JSONEncoder().encode(self) + Data("\n".utf8)
    }
}

/// BSD ソケットの Unix ドメインソケットの下請け。
enum UnixSocket {
    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw ConfigError("ソケットのパスが長すぎます（\(bytes.count) バイト）: \(path)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    private static func makeSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ConfigError("ソケットを作れません: \(String(cString: strerror(errno)))") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    private static func call(_ fd: Int32, _ path: String, _ body: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        var address = try address(path)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func connect(path: String) throws -> Int32 {
        let fd = try makeSocket()
        do {
            guard try call(fd, path, { Darwin.connect($0, $1, $2) }) == 0 else {
                throw ConfigError("\(path) に接続できません: \(String(cString: strerror(errno)))")
            }
        } catch {
            close(fd)
            throw error
        }
        return fd
    }

    /// 0600 のソケットを作って待ち受ける。
    static func listen(path: String) throws -> Int32 {
        let fd = try makeSocket()
        do {
            guard try call(fd, path, { Darwin.bind($0, $1, $2) }) == 0 else {
                throw ConfigError("\(path) に bind できません: \(String(cString: strerror(errno)))")
            }
            guard chmod(path, 0o600) == 0, Darwin.listen(fd, 16) == 0 else {
                throw ConfigError("\(path) を待ち受けにできません: \(String(cString: strerror(errno)))")
            }
        } catch {
            close(fd)
            unlink(path)
            throw error
        }
        return fd
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        var offset = 0
        return data.withUnsafeBytes { buffer in
            while offset < data.count {
                let n = write(fd, buffer.baseAddress! + offset, data.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
    }

    /// 改行までを 1 行として読む。閉じられたら（またはタイムアウトで）nil。
    static func readLine(_ fd: Int32, buffer: inout Data, maxBytes: Int) -> Data? {
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            if let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[(newline + 1)...])
                return Data(line)
            }
            if buffer.count > maxBytes { return nil }
            let n = read(fd, &chunk, chunk.count)
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }
}

/// 中継に接続している 1 本の内部接続。
final class LocalConnection: @unchecked Sendable {
    static let maxLineBytes = 1024 * 1024

    let fd: Int32
    private let writeLock = NSLock()

    init(fd: Int32) { self.fd = fd }

    func send(_ message: LocalMessage) {
        guard let line = try? message.line() else { return }
        writeLock.withLock { _ = UnixSocket.writeAll(fd, line) }
    }

    /// 読み取りを終わらせる。fd を閉じるのは読み取りの側。
    func close() { shutdown(fd, SHUT_RDWR) }
}
