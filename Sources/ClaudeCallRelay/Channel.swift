import Foundation

/// `claude-call channel`: Claude Code が起動する stdio の MCP サーバー（Channels）。
/// 旧世代（2025-11-25）だけを話す。未知の要求には -32601 を返し、接続は切らない。
public enum Channel {
    static let protocolVersion = "2025-11-25"
    static let reconnectSeconds: UInt32 = 3
    static let instructions = """
        `<channel source="claude-call">` は Apple Watch の通話から来た、音声認識による発話です。誤認識を含むことがあります。
        ターン最後の応答文は読み上げられます。短く話し言葉で書き、Markdown・コード・URL・長い列挙は避けてください。
        質問は AskUserQuestion を使わず、文章でしてください。
        """

    public static func run(arguments: [String]) -> Int32 {
        guard arguments.isEmpty else { return fail("引数は取りません") }
        guard let directory = ProcessInfo.processInfo.environment["CLAUDE_PROJECT_DIR"], !directory.isEmpty else {
            return fail("環境変数 CLAUDE_PROJECT_DIR が設定されていません")
        }
        let paths: ConfigPaths
        do { paths = try ConfigPaths.fromEnvironment() } catch { return fail("\(error)") }
        signal(SIGPIPE, SIG_IGN)

        let server = Server(socketPath: paths.socket.path, projectDirectory: directory, parentPID: getppid())
        while let line = readLine(strippingNewline: true) {
            server.handle(line: line)
        }
        return 0  // 標準入力が閉じたら終了する。
    }

    private static func fail(_ reason: String) -> Int32 {
        log(reason)
        return 1
    }

    static func log(_ text: String) {
        FileHandle.standardError.write(Data("channel: \(text)\n".utf8))
    }

    final class Server: @unchecked Sendable {
        let socketPath: String
        let projectDirectory: String
        let parentPID: Int32
        private let outLock = NSLock()
        private let relayLock = NSLock()
        private var relayFD: Int32 = -1
        private var started = false

        init(socketPath: String, projectDirectory: String, parentPID: Int32) {
            self.socketPath = socketPath
            self.projectDirectory = projectDirectory
            self.parentPID = parentPID
        }

        // MARK: Claude Code との JSON-RPC（標準入出力）

        func handle(line: String) {
            guard let data = line.data(using: .utf8),
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let method = json["method"] as? String
            else { return }  // 応答など、処理する要求ではないもの
            let id = json["id"]
            let params = json["params"] as? [String: Any] ?? [:]
            switch method {
            case "initialize":
                reply(id, result: [
                    "protocolVersion": protocolVersion,
                    "capabilities": ["experimental": ["claude/channel": [String: Any](), "claude/channel/permission": [String: Any]()]],
                    "serverInfo": ["name": "claude-call", "version": "1.0.0"],
                    "instructions": instructions,
                ])
            case "notifications/initialized":
                startRelayConnection()
            case "notifications/claude/channel/permission_request":
                forwardPermissionRequest(params)
            case "ping" where id != nil:
                reply(id, result: [String: Any]())
            default:
                if id != nil { replyError(id, code: -32601, message: "Method not found: \(method)") }
            }
        }

        private func write(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
            outLock.withLock {
                FileHandle.standardOutput.write(data + Data("\n".utf8))
            }
        }

        private func reply(_ id: Any?, result: [String: Any]) {
            guard let id else { return }
            write(["jsonrpc": "2.0", "id": id, "result": result])
        }

        private func replyError(_ id: Any?, code: Int, message: String) {
            write(["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]])
        }

        private func notify(_ method: String, _ params: [String: Any]) {
            write(["jsonrpc": "2.0", "method": method, "params": params])
        }

        // MARK: 中継との接続

        private func startRelayConnection() {
            let first: Bool = relayLock.withLock {
                defer { started = true }
                return !started
            }
            guard first else { return }
            Thread.detachNewThread { [self] in connectLoop() }
        }

        /// 中継へつなぎ、切れたら数秒おきにつなぎ直す。失敗のたびに記録する。
        private func connectLoop() {
            while true {
                do {
                    let fd = try UnixSocket.connect(path: socketPath)
                    relayLock.withLock { relayFD = fd }
                    var register = LocalMessage(.register)
                    register.pid = parentPID
                    register.projectDirectory = projectDirectory
                    guard UnixSocket.writeAll(fd, try register.line()) else { throw ConfigError("登録を送れません") }
                    if !listen(fd) { return }
                    Channel.log("中継との接続が切れました。\(reconnectSeconds) 秒後につなぎ直します")
                } catch {
                    Channel.log("中継へ接続できません: \(error)")
                }
                relayLock.withLock {
                    if relayFD >= 0 { close(relayFD) }
                    relayFD = -1
                }
                sleep(reconnectSeconds)
            }
        }

        /// 中継からの行を処理する。置き換えられたら false（つなぎ直さない）、切れたら true。
        private func listen(_ fd: Int32) -> Bool {
            var buffer = Data()
            while let line = UnixSocket.readLine(fd, buffer: &buffer, maxBytes: LocalConnection.maxLineBytes) {
                guard let message = try? JSONDecoder().decode(LocalMessage.self, from: line) else {
                    Channel.log("中継の行を解釈できません")
                    continue
                }
                switch message.type {
                case .utterance:
                    notify("notifications/claude/channel", ["content": message.message ?? "", "meta": [String: Any]()])
                case .permissionAnswer:
                    if let id = message.requestId, let behavior = message.behavior {
                        notify("notifications/claude/channel/permission", ["request_id": id, "behavior": behavior])
                    }
                case .replaced:
                    Channel.log("同じ claude の新しい登録に置き換えられました。つなぎ直しません")
                    return false
                case .error:
                    Channel.log("中継が拒否しました: \(message.reason ?? "")")
                case .ok:
                    break
                default:
                    Channel.log("想定しない種類を受け取りました: \(message.type.rawValue)")
                }
            }
            return true
        }

        private func forwardPermissionRequest(_ params: [String: Any]) {
            guard let requestId = params["request_id"] as? String, let toolName = params["tool_name"] as? String else {
                Channel.log("許可依頼の形式が正しくありません")
                return
            }
            var message = LocalMessage(.permissionRequest)
            message.requestId = requestId
            message.toolName = toolName
            message.description = params["description"] as? String
            message.inputPreview = params["input_preview"] as? String
            let fd = relayLock.withLock { relayFD }
            guard fd >= 0, let line = try? message.line(), UnixSocket.writeAll(fd, line) else {
                Channel.log("許可依頼を中継へ渡せません: \(requestId)")
                return
            }
        }
    }
}
