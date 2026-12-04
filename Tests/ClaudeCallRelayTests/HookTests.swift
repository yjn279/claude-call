import Foundation
import Testing

@testable import ClaudeCallRelay

/// ビルド済みの `claude-call`（テストバンドル（.xctest）と同じ場所にある）。
func executableURL() throws -> URL {
    let argument = try #require(CommandLine.arguments.first { $0.contains(".xctest") })
    let bundle = String(argument[..<argument.range(of: ".xctest")!.upperBound])
    return URL(fileURLWithPath: bundle).deletingLastPathComponent().appendingPathComponent("claude-call")
}

/// 子プロセスとしてフックを動かし、終了コードと標準エラーを返す。
func runHook(home: URL, input: String) throws -> (status: Int32, stderr: String, stdout: String) {
    let process = Process()
    process.executableURL = try executableURL()
    process.arguments = ["hook"]
    process.environment = ["HOME": home.path]
    let stdin = Pipe()
    let stderr = Pipe()
    process.standardInput = stdin
    process.standardError = stderr
    let stdout = Pipe()
    process.standardOutput = stdout
    try process.run()
    _ = ignoreSIGPIPE
    stdin.fileHandleForWriting.write(Data(input.utf8))
    try stdin.fileHandleForWriting.close()
    let error = stderr.fileHandleForReading.readDataToEndOfFile()
    let output = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: error, as: UTF8.self), String(decoding: output, as: UTF8.self))
}

@Suite("HookTests")
struct HookTests {
    @Test func childHookReachesTheSessionOfItsAncestor() throws {
        let paths = try makeTemporaryPaths()
        let registry = SessionRegistry()
        let server = LocalServer(paths: paths, registry: registry)
        try server.start()
        defer { server.stop() }

        // 子プロセスのフックにとって、このテストのプロセスが祖先の claude にあたる。
        let channel = try FakeChannel(socketPath: paths.socket.path)
        defer { channel.close() }
        #expect(try channel.register(pid: getpid(), directory: "/work/app").type == .ok)
        let id = registry.sessionInfos()[0].id

        let start = try runHook(home: paths.home, input: #"{"hook_event_name":"UserPromptSubmit","prompt":"hi"}"#)
        #expect(start.status == 0, "\(start.stderr)")
        #expect(registry.session(id: id)?.busy == true)

        let stop = try runHook(home: paths.home, input: #"{"hook_event_name":"Stop","last_assistant_message":"終わりました"}"#)
        #expect(stop.status == 0, "\(stop.stderr)")
        #expect(registry.session(id: id)?.busy == false)
        #expect(registry.session(id: id)?.lastResponse == "終わりました")
    }

    @Test func failsWithOneWhenNoSessionMatches() throws {
        let paths = try makeTemporaryPaths()
        let server = LocalServer(paths: paths, registry: SessionRegistry())
        try server.start()
        defer { server.stop() }
        let channel = try FakeChannel(socketPath: paths.socket.path)
        defer { channel.close() }
        _ = try channel.register(pid: 1_999_999, directory: "/work/app")  // 祖先にいない PID

        let result = try runHook(home: paths.home, input: #"{"hook_event_name":"Stop"}"#)
        #expect(result.status == 1)
        #expect(result.stderr.contains("該当するセッションがありません"))
    }

    @Test func failsWithOneWhenRelayIsDown() throws {
        let paths = try makeTemporaryPaths()
        let result = try runHook(home: paths.home, input: #"{"hook_event_name":"Stop"}"#)
        #expect(result.status == 1)
        #expect(!result.stderr.isEmpty)
    }

    @Test func failsWithOneOnBrokenInputAndUnhandledEvents() throws {
        let paths = try makeTemporaryPaths()
        let server = LocalServer(paths: paths, registry: SessionRegistry())
        try server.start()
        defer { server.stop() }
        for input in ["", "not json", "[]", #"{"x":1}"#, #"{"hook_event_name":"PreToolUse"}"#, #"{"hook_event_name":"PreToolUse","tool_name":"Bash"}"#, #"{"hook_event_name":"Notification"}"#] {
            let result = try runHook(home: paths.home, input: input)
            #expect(result.status == 1, "\(input)")
            #expect(!result.stderr.isEmpty, "\(input)")
        }
    }
}
