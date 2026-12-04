import ClaudeCallKit
import Foundation

/// 内部向けの口。チャネルとフックは Unix ソケット（0600）だけでここへ来る。
final class LocalServer: @unchecked Sendable {
    let paths: ConfigPaths
    let registry: SessionRegistry
    private let onEvent: @Sendable (SessionEvent) -> Void
    private let shouldDenyQuestion: @Sendable (String) -> Bool
    private var listenFD: Int32 = -1
    private var stopped = false
    private var connections: [LocalConnection] = []
    private let lock = NSLock()

    init(paths: ConfigPaths, registry: SessionRegistry, onEvent: @escaping @Sendable (SessionEvent) -> Void = { _ in },
         shouldDenyQuestion: @escaping @Sendable (String) -> Bool = { _ in false })
    {
        self.paths = paths
        self.registry = registry
        self.onEvent = onEvent
        self.shouldDenyQuestion = shouldDenyQuestion
    }

    func start() throws {
        let path = paths.socket.path
        if let fd = try? UnixSocket.connect(path: path) {
            close(fd)
            throw ConfigError("\(path) に別の中継がいます")
        }
        unlink(path)
        listenFD = try UnixSocket.listen(path: path)
        let fd = listenFD
        Thread.detachNewThread { [self] in acceptLoop(fd) }
    }

    func stop() {
        let open: [LocalConnection] = lock.withLock {
            stopped = true
            return connections
        }
        open.forEach { $0.close() }
        unlink(paths.socket.path)
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func acceptLoop(_ fd: Int32) {
        defer { close(fd) }
        while !isStopped {
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 200) > 0 else { continue }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { continue }
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == geteuid() else {
                FileHandle.standardError.write(Data("local: 別のユーザーの接続を拒否しました\n".utf8))
                close(client)
                continue
            }
            var one: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let connection = LocalConnection(fd: client)
            lock.withLock { connections.append(connection) }
            Thread.detachNewThread { [self] in serve(connection) }
        }
    }

    private func serve(_ connection: LocalConnection) {
        var buffer = Data()
        while let line = UnixSocket.readLine(connection.fd, buffer: &buffer, maxBytes: LocalConnection.maxLineBytes) {
            let reply: LocalMessage
            do {
                reply = handle(try JSONDecoder().decode(LocalMessage.self, from: line), from: connection)
            } catch {
                reply = .failure("メッセージを解釈できません")
            }
            connection.send(reply)
        }
        if let ended = registry.unregister(connection: connection) {
            EventLog.write("セッション解除: \(ended.project)（\(EventLog.short(ended.id))）")
            onEvent(.ended(session: ended.id))
        }
        lock.withLock { connections.removeAll { $0 === connection } }
        close(connection.fd)
    }

    func handle(_ message: LocalMessage, from connection: LocalConnection) -> LocalMessage {
        switch message.type {
        case .register:
            guard let pid = message.pid, let directory = message.projectDirectory, !directory.isEmpty else {
                return .failure("register には pid と projectDirectory が必要です")
            }
            guard registry.session(for: connection) == nil else { return .failure("この接続はすでに登録済みです") }
            let id = registry.register(pid: pid, projectDirectory: directory, connection: connection)
            EventLog.write("セッション登録: \(registry.session(id: id)?.project ?? "")（\(EventLog.short(id))、pid \(pid)）")
            onEvent(.registered(session: id))
            return LocalMessage(.ok)
        case .permissionRequest:
            guard let session = registry.session(for: connection) else { return .failure("セッションが未登録です") }
            guard let id = message.requestId, PermissionRequestID.isValid(id) else {
                return .failure("request_id の形式が正しくありません")
            }
            let permission = SessionRegistry.PendingPermission(
                requestId: id, toolName: message.toolName ?? "", description: message.description ?? "",
                inputPreview: message.inputPreview ?? "")
            var added = false
            registry.update(id: session.id) {
                if !$0.permissions.contains(where: { $0.requestId == id }) {
                    $0.permissions.append(permission)
                    added = true
                }
            }
            if added {
                EventLog.write("許可依頼が到着: \(session.project) \(permission.toolName)（\(id)）")
                onEvent(.permissionRequested(session: session.id, permission))
            }
            return LocalMessage(.ok)
        case .hook:
            guard let session = registry.session(matchingAncestors: message.ancestors ?? []) else {
                EventLog.write("フック \(message.event ?? "（なし）"): 該当するセッションがありません")
                return .failure("該当するセッションがありません")
            }
            switch message.event {
            case "UserPromptSubmit":
                EventLog.write("フック UserPromptSubmit: \(session.project)")
                registry.update(id: session.id) { $0.busy = true }
                onEvent(.promptSubmitted(session: session.id))
            case "Stop":
                var closed: [String] = []
                registry.update(id: session.id) {
                    $0.busy = false
                    $0.lastResponse = message.message
                    closed = $0.permissions.map(\.requestId)
                    $0.permissions = []
                }
                EventLog.write(
                    "フック Stop: \(session.project) 応答 \(message.message?.count ?? 0) 文字、破棄した許可依頼 \(closed.count) 件")
                onEvent(.stopped(session: session.id, text: message.message, closedPermissions: closed))
            case "PreToolUse":
                guard message.toolName == "AskUserQuestion" else {
                    return .failure("扱わない道具です: \(message.toolName ?? "（なし）")")
                }
                var reply = LocalMessage(.ok)
                let deny = shouldDenyQuestion(session.id)
                EventLog.write("フック PreToolUse AskUserQuestion: \(session.project) \(deny ? "拒否" : "許可")")
                if deny {
                    reply.decision = "deny"
                    reply.reason = Switchboard.denyReason
                } else {
                    reply.decision = "allow"
                }
                return reply
            default:
                return .failure("扱わない出来事です: \(message.event ?? "（なし）")")
            }
            return LocalMessage(.ok)
        case .ok, .error, .utterance, .permissionAnswer, .replaced:
            return .failure("受け付けない種類です: \(message.type.rawValue)")
        }
    }
}
