import Foundation
import Testing

@testable import ClaudeCallRelay

@Suite("SetupTests")
struct SetupTests {
    let root: URL
    let paths: ConfigPaths
    let keyFile: String

    init() throws {
        root = URL(fileURLWithPath: "/tmp/cc.\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        paths = ConfigPaths(home: root)
        keyFile = root.appendingPathComponent("k.p8").path
        try Self.generateKey(at: keyFile)
    }

    static func generateKey(at path: String) throws {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = [
            "-c", "openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt -out '\(path)'",
        ]
        shell.standardError = FileHandle.nullDevice
        try shell.run()
        shell.waitUntilExit()
        #expect(shell.terminationStatus == 0)
    }

    var args: [String] {
        [
            "--host", "call.example.invalid", "--team-id", "ABCDE12345", "--key-id", "KEY1234567",
            "--key-file", keyFile, "--bundle-id", "com.example.claudecall",
        ]
    }

    func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! Int) & 0o777
    }

    @Test func writesFilesWithExpectedModes() throws {
        try Setup.run(arguments: args, paths: paths, executable: "/opt/cc/claude-call")
        #expect(try mode(paths.directory) == 0o700)
        for file in [paths.config, paths.authKey, paths.watchXcconfig, paths.mcpConfig, paths.settings] {
            #expect(try mode(file) == 0o600, "\(file.lastPathComponent)")
        }
        let config = try Config.load(paths: paths)
        #expect(config.host == "call.example.invalid")
        #expect(config.port == 8765)
        #expect(config.idleSeconds == 120)
        #expect(config.apnsEnvironment == .development)
        #expect(config.token.count == 64)
    }

    @Test func writesMcpSettingsAndLaunchAgent() throws {
        try Setup.run(arguments: args, paths: paths, executable: "/opt/cc/claude-call")
        let mcp = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.mcpConfig)) as! [String: Any]
        let server = (mcp["mcpServers"] as! [String: Any])["claude-call"] as! [String: Any]
        #expect(server["command"] as? String == "/opt/cc/claude-call")
        #expect(server["args"] as? [String] == ["channel"])

        let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.settings)) as! [String: Any]
        let hooks = settings["hooks"] as! [String: Any]
        #expect(Set(hooks.keys) == ["Stop", "UserPromptSubmit", "PreToolUse"])
        let pre = (hooks["PreToolUse"] as! [[String: Any]])[0]
        #expect(pre["matcher"] as? String == "AskUserQuestion")
        #expect(((pre["hooks"] as! [[String: Any]])[0]["command"] as? String)?.hasSuffix(" hook") == true)

        let plist =
            try PropertyListSerialization.propertyList(from: Data(contentsOf: paths.launchAgent), format: nil)
            as! [String: Any]
        #expect(plist["ProgramArguments"] as? [String] == ["/opt/cc/claude-call", "relay"])

        let xcconfig = try String(contentsOf: paths.watchXcconfig, encoding: .utf8)
        #expect(xcconfig.contains("CLAUDE_CALL_HOST = call.example.invalid"))
        #expect(xcconfig.contains("DEVELOPMENT_TEAM = ABCDE12345"))
    }

    @Test func secondRunFailsAndKeepsFiles() throws {
        try Setup.run(arguments: args, paths: paths, executable: "/opt/cc/claude-call")
        let before = try Data(contentsOf: paths.config)
        #expect(throws: ConfigError.self) {
            try Setup.run(arguments: args, paths: paths, executable: "/opt/cc/claude-call")
        }
        #expect(try Data(contentsOf: paths.config) == before)
    }

    @Test func brokenKeyWritesNothing() throws {
        try "not a key".write(toFile: keyFile, atomically: true, encoding: .utf8)
        #expect(throws: ConfigError.self) {
            try Setup.run(arguments: args, paths: paths, executable: "/opt/cc/claude-call")
        }
        #expect(!FileManager.default.fileExists(atPath: paths.directory.path))
        #expect(!FileManager.default.fileExists(atPath: paths.launchAgent.path))
    }

    @Test func missingArgumentFails() {
        #expect(throws: ConfigError.self) { try Setup.parse(["--host", "x"]) }
        #expect(throws: ConfigError.self) { try Setup.parse(["--bogus", "x"]) }
    }

    @Test func loadRejectsBadModeAndMissingValues() throws {
        try Setup.run(arguments: args, paths: paths, executable: "/opt/cc/claude-call")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: paths.config.path)
        #expect(throws: ConfigError.self) { try Config.load(paths: paths) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.config.path)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.directory.path)
        #expect(throws: ConfigError.self) { try Config.load(paths: paths) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.directory.path)

        try Data(#"{"host":"h"}"#.utf8).write(to: paths.config)
        #expect(throws: ConfigError.self) { try Config.load(paths: paths) }
    }
}
