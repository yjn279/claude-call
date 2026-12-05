import ClaudeCallKit
import Foundation
import Network

/// 通話の WebSocket。ハンドラーは `Gateway.CallHandler` の中で設定する（接続のキュー上で呼ばれる）。
public final class WebSocketPeer: @unchecked Sendable {
    public var onText: (@Sendable (String) -> Void)?
    public var onBinary: (@Sendable (Data) -> Void)?
    public var onClose: (@Sendable () -> Void)?

    private let connection: NWConnection
    private let queue: DispatchQueue
    private var finished = false
    fileprivate var finishHook: (@Sendable () -> Void)?

    fileprivate init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    public func sendText(_ text: String) {
        queue.async { self.write(WebSocketFrame.encode(opcode: 0x1, payload: Data(text.utf8))) }
    }

    public func sendBinary(_ data: Data) {
        queue.async { self.write(WebSocketFrame.encode(opcode: 0x2, payload: data)) }
    }

    /// 理由を添えて閉じる。
    public func close(code: UInt16 = 1000, reason: String = "") {
        queue.async { self.closeNow(code: code, reason: reason) }
    }

    fileprivate func write(_ data: Data) {
        guard !finished else { return }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    fileprivate func closeNow(code: UInt16, reason: String) {
        guard !finished else { return }
        let frame = WebSocketFrame.encode(opcode: 0x8, payload: WebSocketFrame.closePayload(code: code, reason: reason))
        connection.send(content: frame, completion: .contentProcessed { [connection] _ in connection.cancel() })
        finish()
    }

    fileprivate func finish() {
        guard !finished else { return }
        finished = true
        finishHook?()
        onClose?()
    }
}

/// 外部向けの口。127.0.0.1 だけで待ち受け、全要求でトークンを照合する。
public final class Gateway: @unchecked Sendable {
    /// 通話の WebSocket に切り替えたときに呼ばれる。
    public typealias CallHandler = @Sendable (_ sessionID: String, _ peer: WebSocketPeer) -> Void

    let config: Config
    let paths: ConfigPaths
    let sessions: @Sendable () -> [SessionInfo]
    let onCall: CallHandler
    let requestTimeout: TimeInterval
    let queue = DispatchQueue(label: "claude-call.gateway")
    private var listener: NWListener?
    private var activeCall = false

    public init(config: Config, paths: ConfigPaths,
                sessions: @escaping @Sendable () -> [SessionInfo], requestTimeout: TimeInterval = 10,
                onCall: @escaping CallHandler)
    {
        self.requestTimeout = requestTimeout
        self.config = config
        self.paths = paths
        self.sessions = sessions
        self.onCall = onCall
    }

    /// 待ち受けを始め、準備ができるまで待つ。失敗は理由付きで投げる。ポート 0 なら空いている番号を使う。
    @discardableResult
    public func start() throws -> UInt16 {
        let parameters = NWParameters.tcp
        let port = NWEndpoint.Port(rawValue: UInt16(config.port)) ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        let listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        let failure = Locked<Error?>(nil)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case let .failed(error):
                failure.set(error)
                ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            GatewayConnection(connection: connection, gateway: self).start()
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else {
            listener.cancel()
            throw ConfigError("127.0.0.1:\(config.port) の待ち受けを始められません（タイムアウト）")
        }
        if let error = failure.get() {
            listener.cancel()
            throw ConfigError("127.0.0.1:\(config.port) で待ち受けられません: \(error)")
        }
        self.listener = listener
        return listener.port?.rawValue ?? UInt16(config.port)
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: 接続のキュー上で呼ばれる

    func authorized(_ request: HTTPRequest) -> Bool {
        let expected = Array(Wire.authorizationHeader(token: config.token).utf8)
        let given = Array((request.headers["authorization"] ?? "").utf8)
        var difference = expected.count ^ given.count
        for i in 0..<expected.count { difference |= Int(expected[i] ^ (i < given.count ? given[i] : 0)) }
        return difference == 0
    }

    func sessionsJSON() -> Data {
        (try? JSONEncoder().encode(sessions())) ?? Data("[]".utf8)
    }

    func hasSession(_ id: String) -> Bool { sessions().contains { $0.id == id } }

    /// 通話の枠を取る。すでに通話中なら false。
    func claimCall() -> Bool {
        if activeCall { return false }
        activeCall = true
        return true
    }

    func releaseCall() { activeCall = false }

    /// 端末トークンを `device.json` に 0600 で保存する。
    func saveDevice(token: String) throws {
        struct Device: Codable { var token: String }
        let data = try JSONEncoder().encode(Device(token: token))
        let temporary = paths.directory.appendingPathComponent("device.json.tmp")
        try? FileManager.default.removeItem(at: temporary)
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600])
        else {
            throw ConfigError("\(temporary.path) を書けません")
        }
        guard rename(temporary.path, paths.device.path) == 0 else {
            throw ConfigError("\(paths.device.path) へ移せません: \(String(cString: strerror(errno)))")
        }
    }
}

/// 1 本の接続。要求を 1 件読んで応答するか、通話の WebSocket に切り替える。
final class GatewayConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let gateway: Gateway
    private var parser = HTTPRequestParser()
    private var webSocket: (peer: WebSocketPeer, parser: WebSocketParser)?
    private var timeout: DispatchWorkItem?
    private var done = false

    init(connection: NWConnection, gateway: Gateway) {
        self.connection = connection
        self.gateway = gateway
    }

    func start() {
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .failed, .cancelled: webSocket?.peer.finish()
            default: break
            }
        }
        let timeout = DispatchWorkItem { [self] in
            guard webSocket == nil, !done else { return }
            connection.cancel()
        }
        self.timeout = timeout
        gateway.queue.asyncAfter(deadline: .now() + gateway.requestTimeout, execute: timeout)
        connection.start(queue: gateway.queue)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty { handle(data) }
            if error != nil || isComplete {
                webSocket?.peer.finish()
                connection.cancel()
            } else if !done || webSocket != nil {
                receive()
            }
        }
    }

    private func handle(_ data: Data) {
        if var ws = webSocket {
            do {
                let messages = try ws.parser.feed(data)
                webSocket = ws
                for message in messages { dispatch(message, peer: ws.peer) }
            } catch let error as WebSocketError {
                ws.peer.closeNow(code: error.closeCode, reason: "")
            } catch {
                ws.peer.closeNow(code: 1002, reason: "")
            }
            return
        }
        guard !done else { return }
        do {
            guard let (request, rest) = try parser.feed(data) else { return }
            route(request, rest: rest)
        } catch let error as HTTPParseError {
            respond(HTTPResponse.text(error.status, HTTPResponse.reason(for: error.status)))
        } catch {
            respond(HTTPResponse.text(400, "Bad Request"))
        }
    }

    private func dispatch(_ message: WebSocketMessage, peer: WebSocketPeer) {
        switch message {
        case let .text(text): peer.onText?(text)
        case let .binary(data): peer.onBinary?(data)
        case let .ping(payload): peer.write(WebSocketFrame.encode(opcode: 0xA, payload: payload))
        case .pong: break
        case .close: peer.closeNow(code: 1000, reason: "")
        }
    }

    private func respond(_ data: Data) {
        done = true
        timeout?.cancel()
        connection.send(content: data, completion: .contentProcessed { [connection] _ in connection.cancel() })
    }

    private func route(_ request: HTTPRequest, rest: Data) {
        guard gateway.authorized(request) else {
            return respond(HTTPResponse.make(status: 401, reason: "Unauthorized",
                                             headers: [("WWW-Authenticate", "Bearer")]))
        }
        switch request.path {
        case Wire.sessionsPath:
            guard request.method == "GET" else { return respond(HTTPResponse.text(405, "Method Not Allowed")) }
            respond(HTTPResponse.json(gateway.sessionsJSON()))
        case Wire.devicePath:
            guard request.method == "PUT" else { return respond(HTTPResponse.text(405, "Method Not Allowed")) }
            putDevice(request)
        case Wire.callPath:
            guard request.method == "GET" else { return respond(HTTPResponse.text(405, "Method Not Allowed")) }
            upgrade(request, rest: rest)
        default:
            respond(HTTPResponse.text(404, "Not Found"))
        }
    }

    private func putDevice(_ request: HTTPRequest) {
        let token = String(decoding: request.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.count <= 1024, token.allSatisfy(\.isHexDigit) else {
            return respond(HTTPResponse.text(400, "Bad Request"))
        }
        do {
            try gateway.saveDevice(token: token)
            EventLog.write("端末トークンを登録しました（\(token.count) 文字）")
            respond(HTTPResponse.make(status: 204, reason: "No Content"))
        } catch {
            EventLog.write("端末トークンを保存できません: \(error)")
            respond(HTTPResponse.text(500, "Internal Server Error"))
        }
    }

    private func upgrade(_ request: HTTPRequest, rest: Data) {
        let tokens = { (name: String) in
            (request.headers[name] ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        guard tokens("upgrade").contains("websocket"), tokens("connection").contains("upgrade"),
            request.headers["sec-websocket-version"] == "13",
            let key = request.headers["sec-websocket-key"], !key.isEmpty
        else {
            return respond(HTTPResponse.text(400, "Bad Request"))
        }
        guard let session = request.query[Wire.callSessionQuery], gateway.hasSession(session) else {
            return respond(HTTPResponse.text(404, "Not Found"))
        }
        guard gateway.claimCall() else { return respond(HTTPResponse.text(409, "Conflict")) }

        done = true
        timeout?.cancel()
        let peer = WebSocketPeer(connection: connection, queue: gateway.queue)
        peer.finishHook = { [gateway] in gateway.releaseCall() }
        webSocket = (peer, WebSocketParser(maxMessageBytes: Wire.maxBinaryMessageBytes))
        let response = HTTPResponse.make(
            status: 101, reason: "Switching Protocols",
            headers: [("Upgrade", "websocket"), ("Connection", "Upgrade"),
                      ("Sec-WebSocket-Accept", WebSocketFrame.acceptKey(for: key))],
            closing: false)
        connection.send(content: response, completion: .contentProcessed { _ in })
        gateway.onCall(session, peer)
        if !rest.isEmpty { handle(rest) }
    }
}

/// 値を 1 つ、ロックして持つ。
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ new: Value) { lock.withLock { value = new } }
}
