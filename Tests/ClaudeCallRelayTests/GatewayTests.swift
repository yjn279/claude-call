import Foundation
import Testing

import ClaudeCallKit
@testable import ClaudeCallRelay

/// 生のソケットで要求を送り、応答の全文を読む（サーバーは応答のあと接続を閉じる）。
private func rawRequest(port: UInt16, _ request: String, keepOpen: Bool = false) -> (head: String, body: String, fd: Int32) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    precondition(connected == 0, "connect failed")
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    _ = request.withCString { send(fd, $0, strlen($0), 0) }
    var received = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = recv(fd, &buffer, buffer.count, 0)
        if n <= 0 { break }
        received.append(contentsOf: buffer[0..<n])
        if keepOpen, received.range(of: Data("\r\n\r\n".utf8)) != nil { break }
    }
    if !keepOpen { close(fd) }
    let text = String(decoding: received, as: UTF8.self)
    let parts = text.components(separatedBy: "\r\n\r\n")
    return (parts[0], parts.dropFirst().joined(separator: "\r\n\r\n"), fd)
}

private func status(_ head: String) -> Int {
    Int(head.split(separator: " ").dropFirst().first ?? "") ?? -1
}

@Suite("GatewayTests")
struct GatewayTests {
    let root: URL
    let paths: ConfigPaths
    let token = String(repeating: "ab", count: 32)

    init() throws {
        root = URL(fileURLWithPath: "/tmp/cc.\(UUID().uuidString.prefix(6))", isDirectory: true)
        paths = ConfigPaths(home: root)
        try FileManager.default.createDirectory(at: paths.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    func makeGateway(sessions: [SessionInfo] = [], timeout: TimeInterval = 10,
                     onCall: @escaping Gateway.CallHandler = { _, _ in }) throws -> (Gateway, UInt16)
    {
        let config = Config(host: "h.example.invalid", port: 0, token: token, idleSeconds: 120, teamId: "T",
                            keyId: "K", bundleId: "b", apnsEnvironment: .development)
        let gateway = Gateway(config: config, paths: paths, sessions: { sessions }, requestTimeout: timeout, onCall: onCall)
        return (gateway, try gateway.start())
    }

    func get(_ path: String, auth: String?, extra: String = "") -> String {
        "GET \(path) HTTP/1.1\r\nHost: x\r\n" + (auth.map { "Authorization: \($0)\r\n" } ?? "") + extra + "\r\n"
    }

    let upgradeHeaders = "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"

    @Test func rejectsMissingAndWrongToken() throws {
        let (gateway, port) = try makeGateway(sessions: [SessionInfo(id: "s1", project: "secret-project", busy: false, pending: 0)])
        defer { gateway.stop() }
        let wrong = Wire.authorizationHeader(token: String(repeating: "cd", count: 32))
        for auth in [nil, wrong, "Bearer", token] as [String?] {
            for request in [
                get("/sessions", auth: auth),
                "PUT /device HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n" + (auth.map { "Authorization: \($0)\r\n" } ?? "") + "\r\nabcd",
                get("/call?session=s1", auth: auth, extra: upgradeHeaders),
                get("/nowhere", auth: auth),
            ] {
                let response = rawRequest(port: port, request)
                #expect(status(response.head) == 401)
                #expect(!response.body.contains("secret-project"))
            }
        }
        #expect(!FileManager.default.fileExists(atPath: paths.device.path))
    }

    @Test func sessionsReturnsJSONArray() throws {
        let (empty, port) = try makeGateway()
        defer { empty.stop() }
        let response = rawRequest(port: port, get("/sessions", auth: Wire.authorizationHeader(token: token)))
        #expect(status(response.head) == 200)
        #expect(response.body == "[]")

        let (full, port2) = try makeGateway(sessions: [SessionInfo(id: "s1", project: "p", busy: true, pending: 2)])
        defer { full.stop() }
        let r2 = rawRequest(port: port2, get("/sessions", auth: Wire.authorizationHeader(token: token)))
        let decoded = try JSONDecoder().decode([SessionInfo].self, from: Data(r2.body.utf8))
        #expect(decoded == [SessionInfo(id: "s1", project: "p", busy: true, pending: 2)])
    }

    @Test func putDeviceStoresTokenWithMode0600() throws {
        let (gateway, port) = try makeGateway()
        defer { gateway.stop() }
        let auth = "Authorization: \(Wire.authorizationHeader(token: token))\r\n"
        let ok = rawRequest(port: port, "PUT /device HTTP/1.1\r\nHost: x\r\n\(auth)Content-Length: 8\r\n\r\nAB12cd34")
        #expect(status(ok.head) == 204)
        let attributes = try FileManager.default.attributesOfItem(atPath: paths.device.path)
        #expect((attributes[.posixPermissions] as! Int) & 0o777 == 0o600)
        #expect(try String(contentsOf: paths.device, encoding: .utf8).contains("AB12cd34"))
        let bad = rawRequest(port: port, "PUT /device HTTP/1.1\r\nHost: x\r\n\(auth)Content-Length: 3\r\n\r\nxyz")
        #expect(status(bad.head) == 400)
    }

    @Test func enforcesSizeLimits() throws {
        let (gateway, port) = try makeGateway()
        defer { gateway.stop() }
        let auth = Wire.authorizationHeader(token: token)
        let bigHeader = rawRequest(port: port, get("/sessions", auth: auth, extra: "X-Big: " + String(repeating: "a", count: 17 * 1024) + "\r\n"))
        #expect(status(bigHeader.head) == 431)
        let bigBody = rawRequest(port: port, "PUT /device HTTP/1.1\r\nHost: x\r\nAuthorization: \(auth)\r\nContent-Length: 65537\r\n\r\n")
        #expect(status(bigBody.head) == 413)
        #expect(!FileManager.default.fileExists(atPath: paths.device.path))
    }

    @Test func dropsConnectionWithoutCompleteHeaders() throws {
        let (gateway, port) = try makeGateway(timeout: 0.3)
        defer { gateway.stop() }
        let start = Date()
        let response = rawRequest(port: port, "GET /sessions HTTP/1.1\r\nHost: x\r\n")
        #expect(response.head.isEmpty)
        #expect(Date().timeIntervalSince(start) < 3)
    }

    @Test func callRequiresKnownSessionAndSingleConnection() async throws {
        let (gateway, port) = try makeGateway(sessions: [SessionInfo(id: "s1", project: "p", busy: false, pending: 0)]) { _, peer in
            peer.onBinary = { peer.sendBinary($0) }
            peer.onText = { peer.sendText($0.uppercased()) }
        }
        defer { gateway.stop() }
        let auth = Wire.authorizationHeader(token: token)

        #expect(status(rawRequest(port: port, get("/call?session=nope", auth: auth, extra: upgradeHeaders)).head) == 404)
        #expect(status(rawRequest(port: port, get("/call?session=s1", auth: auth)).head) == 400)

        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/call?session=s1")!)
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        let task = URLSession(configuration: .ephemeral).webSocketTask(with: request)
        task.resume()
        try await task.send(.string("hello"))
        guard case let .string(text) = try await task.receive() else {
            Issue.record("text expected")
            return
        }
        #expect(text == "HELLO")
        try await task.send(.data(Data([1, 2, 3])))
        guard case let .data(data) = try await task.receive() else {
            Issue.record("binary expected")
            return
        }
        #expect(data == Data([1, 2, 3]))

        let second = rawRequest(port: port, get("/call?session=s1", auth: auth, extra: upgradeHeaders))
        #expect(status(second.head) == 409)

        task.cancel(with: .normalClosure, reason: nil)
        var reopened = 0
        for _ in 0..<50 where reopened != 101 {
            try await Task.sleep(for: .milliseconds(100))
            let r = rawRequest(port: port, get("/call?session=s1", auth: auth, extra: upgradeHeaders), keepOpen: true)
            reopened = status(r.head)
            close(r.fd)
        }
        #expect(reopened == 101)
    }

    @Test func httpParserHandlesSplitInputAndRejectsBadRequests() throws {
        var parser = HTTPRequestParser()
        #expect(try parser.feed(Data("PUT /device?a=1 HTTP/1.1\r\nContent-Le".utf8)) == nil)
        #expect(try parser.feed(Data("ngth: 3\r\nX: y\r\n\r\nab".utf8)) == nil)
        let (request, rest) = try #require(try parser.feed(Data("cEXTRA".utf8)))
        #expect(request.method == "PUT" && request.path == "/device" && request.query == ["a": "1"])
        #expect(request.body == Data("abc".utf8) && rest == Data("EXTRA".utf8))

        var chunked = HTTPRequestParser()
        #expect(throws: HTTPParseError.self) {
            try chunked.feed(Data("PUT /d HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
        }
        var garbage = HTTPRequestParser()
        #expect(throws: HTTPParseError.self) { try garbage.feed(Data("nonsense\r\n\r\n".utf8)) }
    }

    @Test func webSocketParserUnmasksAndRejectsViolations() throws {
        func masked(_ opcode: UInt8, _ payload: [UInt8], fin: Bool = true) -> Data {
            let mask: [UInt8] = [1, 2, 3, 4]
            var frame: [UInt8] = [(fin ? 0x80 : 0) | opcode, 0x80 | UInt8(payload.count)] + mask
            for (i, byte) in payload.enumerated() { frame.append(byte ^ mask[i % 4]) }
            return Data(frame)
        }
        var parser = WebSocketParser(maxMessageBytes: 64)
        #expect(try parser.feed(masked(1, Array("hi".utf8), fin: false) + masked(0, Array("!".utf8))) == [.text("hi!")])
        #expect(try parser.feed(masked(2, [9, 8])) == [.binary(Data([9, 8]))])
        #expect(try parser.feed(masked(9, [7])) == [.ping(Data([7]))])

        var unmasked = WebSocketParser(maxMessageBytes: 64)
        #expect(throws: WebSocketError.self) { try unmasked.feed(Data([0x82, 0x01, 0x00])) }
        var tooBig = WebSocketParser(maxMessageBytes: 64)
        #expect(throws: WebSocketError.messageTooLarge) { try tooBig.feed(Data([0x82, 0xFE, 0x01, 0x00])) }
    }

    @Test func websocketAcceptKeyMatchesRFC() {
        #expect(WebSocketFrame.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }
}
