import Foundation
import Testing

@testable import ClaudeCallRelay

/// 偽の MCP クライアント。`claude-call channel` を子プロセスとして起動し、stdio で話す。
final class FakeMCPClient {
    let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private var buffer = Data()
    private var nextID = 1

    init(home: URL, projectDirectory: String? = "/work/app") throws {
        let argument = try #require(CommandLine.arguments.first { $0.contains(".xctest") })
        let bundle = String(argument[..<argument.range(of: ".xctest")!.upperBound])
        process.executableURL = URL(fileURLWithPath: bundle).deletingLastPathComponent().appendingPathComponent("claude-call")
        process.arguments = ["channel"]
        var environment = ["HOME": home.path]
        if let projectDirectory { environment["CLAUDE_PROJECT_DIR"] = projectDirectory }
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    deinit { terminate() }

    func terminate() {
        if process.isRunning { process.terminate() }
    }

    func send(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(UInt8(ascii: "\n"))
        _ = ignoreSIGPIPE
        stdin.fileHandleForWriting.write(data)
    }

    func closeInput() throws { try stdin.fileHandleForWriting.close() }

    /// 1 行読む。5 秒以内に来なければ nil。
    func readMessage() -> [String: Any]? {
        let fd = stdout.fileHandleForReading.fileDescriptor
        var timeout = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            if let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[(newline + 1)...])
                return (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any]
            }
            guard poll(&timeout, 1, 5000) > 0 else { return nil }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    func request(_ method: String, params: [String: Any] = [:]) throws -> [String: Any] {
        let id = nextID
        nextID += 1
        try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        let reply = try #require(readMessage())
        #expect(reply["id"] as? Int == id)
        return reply
    }

    func initialize() throws -> [String: Any] {
        let reply = try request("initialize", params: [
            "protocolVersion": "2025-11-25", "capabilities": [String: Any](),
            "clientInfo": ["name": "fake", "version": "0"],
        ])
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        return reply
    }

    func waitForExit(seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning, Date() < deadline { usleep(10_000) }
        return !process.isRunning
    }
}

@Suite("ChannelTests")
struct ChannelTests {
    private func relay() throws -> (paths: ConfigPaths, registry: SessionRegistry, server: LocalServer) {
        let paths = try makeTemporaryPaths()
        let registry = SessionRegistry()
        let server = LocalServer(paths: paths, registry: registry)
        try server.start()
        return (paths, registry, server)
    }

    @Test func initializeAdvertisesLegacyChannelWithPermissionRelay() throws {
        let paths = try makeTemporaryPaths()
        let client = try FakeMCPClient(home: paths.home)
        let result = try #require(try client.initialize()["result"] as? [String: Any])
        let version = try #require(result["protocolVersion"] as? String)
        #expect(version < "2026-07-28")
        let experimental = try #require((result["capabilities"] as? [String: Any])?["experimental"] as? [String: Any])
        #expect(experimental["claude/channel"] != nil)
        #expect(experimental["claude/channel/permission"] != nil)
        #expect((result["serverInfo"] as? [String: Any])?["name"] as? String == "claude-call")
        #expect(!((result["instructions"] as? String) ?? "").isEmpty)
    }

    @Test func unknownRequestsGetMethodNotFoundAndConnectionContinues() throws {
        let paths = try makeTemporaryPaths()
        let client = try FakeMCPClient(home: paths.home)
        let discover = try client.request("server/discover")
        #expect((discover["error"] as? [String: Any])?["code"] as? Int == -32601)
        #expect(try client.request("ping")["result"] != nil)
        #expect((try client.initialize()["result"] as? [String: Any]) != nil)
    }

    @Test func registersOnlyAfterInitializedNotification() throws {
        let (paths, registry, server) = try relay()
        defer { server.stop() }
        let client = try FakeMCPClient(home: paths.home)
        _ = try client.request("initialize", params: ["protocolVersion": "2025-11-25"])
        usleep(500_000)
        #expect(registry.sessionInfos().isEmpty)
        try client.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        #expect(eventually { registry.sessionInfos().count == 1 })
        #expect(registry.session(matchingAncestors: [getpid()]) != nil)
        #expect(registry.sessionInfos()[0].project == "app")
    }

    @Test func sameParentPIDYieldsOneSession() throws {
        let (paths, registry, server) = try relay()
        defer { server.stop() }
        let first = try FakeMCPClient(home: paths.home)
        _ = try first.initialize()
        #expect(eventually { registry.sessionInfos().count == 1 })
        let firstID = registry.sessionInfos()[0].id
        let second = try FakeMCPClient(home: paths.home)
        _ = try second.initialize()
        #expect(eventually { registry.sessionInfos().first?.id != firstID })
        #expect(registry.sessionInfos().count == 1)
        // 置き換えられた側はつなぎ直して奪い返さない。
        sleep(4)
        #expect(registry.sessionInfos().count == 1)
        #expect(registry.sessionInfos()[0].id == registry.session(matchingAncestors: [getpid()])?.id)
        first.terminate()
        second.terminate()
    }

    @Test func utteranceBecomesChannelNotification() throws {
        let (paths, registry, server) = try relay()
        defer { server.stop() }
        let client = try FakeMCPClient(home: paths.home)
        _ = try client.initialize()
        #expect(eventually { registry.sessionInfos().count == 1 })
        let session = try #require(registry.session(id: registry.sessionInfos()[0].id))
        session.connection.send(.utterance("テストです"))
        let message = try #require(client.readMessage())
        #expect(message["method"] as? String == "notifications/claude/channel")
        #expect(message["id"] == nil)
        let params = try #require(message["params"] as? [String: Any])
        #expect(params["content"] as? String == "テストです")
        #expect(params["meta"] is [String: Any])
    }

    @Test func permissionRequestIsPendingAndAnswerComesBack() throws {
        let (paths, registry, server) = try relay()
        defer { server.stop() }
        let client = try FakeMCPClient(home: paths.home)
        _ = try client.initialize()
        #expect(eventually { registry.sessionInfos().count == 1 })
        try client.send([
            "jsonrpc": "2.0", "method": "notifications/claude/channel/permission_request",
            "params": ["request_id": "abcde", "tool_name": "Bash", "description": "ls", "input_preview": "ls -la"],
        ])
        #expect(eventually { registry.sessionInfos()[0].pending == 1 })
        let session = try #require(registry.session(id: registry.sessionInfos()[0].id))
        session.connection.send(.permissionAnswer(requestId: "abcde", behavior: "allow"))
        let message = try #require(client.readMessage())
        #expect(message["method"] as? String == "notifications/claude/channel/permission")
        let params = try #require(message["params"] as? [String: Any])
        #expect(params["request_id"] as? String == "abcde")
        #expect(params["behavior"] as? String == "allow")
    }

    @Test func exitsWithinTwoSecondsWhenInputCloses() throws {
        let (paths, registry, server) = try relay()
        defer { server.stop() }
        let client = try FakeMCPClient(home: paths.home)
        _ = try client.initialize()
        #expect(eventually { registry.sessionInfos().count == 1 })
        try client.closeInput()
        #expect(client.waitForExit(seconds: 2))
        #expect(client.process.terminationStatus == 0)
    }

    @Test func failsWithoutProjectDirectory() throws {
        let paths = try makeTemporaryPaths()
        let client = try FakeMCPClient(home: paths.home, projectDirectory: nil)
        #expect(client.waitForExit(seconds: 2))
        #expect(client.process.terminationStatus == 1)
    }
}
