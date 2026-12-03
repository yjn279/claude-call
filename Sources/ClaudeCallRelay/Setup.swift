import CryptoKit
import Foundation

/// `claude-call setup`。秘密を生成し、設定一式を書き出す。
public enum Setup {
    struct Options {
        var host = ""
        var teamId = ""
        var keyId = ""
        var keyFile = ""
        var bundleId = ""
    }

    static let usage = "使い方: claude-call setup --host <公開ホスト名> --team-id <ID> --key-id <ID> --key-file <.p8> --bundle-id <ID>"

    static func parse(_ arguments: [String]) throws -> Options {
        var options = Options()
        var index = 0
        while index < arguments.count {
            let name = arguments[index]
            guard index + 1 < arguments.count else { throw ConfigError("\(name) の値がありません\n\(usage)") }
            let value = arguments[index + 1]
            switch name {
            case "--host": options.host = value
            case "--team-id": options.teamId = value
            case "--key-id": options.keyId = value
            case "--key-file": options.keyFile = value
            case "--bundle-id": options.bundleId = value
            default: throw ConfigError("不明な引数: \(name)\n\(usage)")
            }
            index += 2
        }
        for (name, value) in [
            ("--host", options.host), ("--team-id", options.teamId), ("--key-id", options.keyId),
            ("--key-file", options.keyFile), ("--bundle-id", options.bundleId),
        ] where value.isEmpty {
            throw ConfigError("\(name) が必要です\n\(usage)")
        }
        return options
    }

    public static func run(arguments: [String]) throws {
        let paths = try ConfigPaths.fromEnvironment()
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
        try run(arguments: arguments, paths: paths, executable: executable.path)
        print("設定を \(paths.directory.path) に書き出しました")
    }

    static func run(arguments: [String], paths: ConfigPaths, executable: String) throws {
        let options = try parse(arguments)
        let fm = FileManager.default

        // 書き込みの前に、中断すべき条件をすべて確かめる。
        for file in paths.secretFiles + [paths.launchAgent] where fm.fileExists(atPath: file.path) {
            throw ConfigError("既存の設定があります: \(file.path)。何も書かずに中断しました")
        }
        guard executable.hasPrefix("/") else { throw ConfigError("実行ファイルの絶対パスを得られません: \(executable)") }
        let keyPEM: String
        do {
            keyPEM = try String(contentsOfFile: options.keyFile, encoding: .utf8)
            _ = try P256.Signing.PrivateKey(pemRepresentation: keyPEM)
        } catch {
            throw ConfigError("\(options.keyFile) を P-256 の秘密鍵（PKCS#8）として読めません: \(error)")
        }

        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw ConfigError("乱数を生成できません")
        }
        let config = Config(
            host: options.host, port: Config.defaultPort,
            token: bytes.map { String(format: "%02x", $0) }.joined(),
            idleSeconds: Config.defaultIdleSeconds, teamId: options.teamId, keyId: options.keyId,
            bundleId: options.bundleId, apnsEnvironment: .development)
        try config.validate(configPath: "設定")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let command = "'\(executable.replacingOccurrences(of: "'", with: "'\\''"))' hook"
        let hook: [String: Any] = ["hooks": [["type": "command", "command": command]]]
        let questionHook: [String: Any] = ["matcher": "AskUserQuestion", "hooks": hook["hooks"]!]
        let json = { (object: Any) throws -> Data in
            try JSONSerialization.data(
                withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        }
        let plist = try PropertyListSerialization.data(
            fromPropertyList: [
                "Label": Config.launchAgentLabel,
                "ProgramArguments": [executable, "relay"],
                "RunAtLoad": true,
                "KeepAlive": true,
                "StandardOutPath": paths.logDirectory.appendingPathComponent("relay.log").path,
                "StandardErrorPath": paths.logDirectory.appendingPathComponent("relay.log").path,
            ] as [String: Any], format: .xml, options: 0)
        let xcconfig = """
            DEVELOPMENT_TEAM = \(config.teamId)
            PRODUCT_BUNDLE_IDENTIFIER = \(config.bundleId)
            CLAUDE_CALL_HOST = \(config.host)
            CLAUDE_CALL_TOKEN = \(config.token)

            """

        try makeDirectory(paths.directory, mode: 0o700)
        try makeDirectory(paths.logDirectory, mode: 0o700)
        try makeDirectory(paths.launchAgent.deletingLastPathComponent(), mode: nil)
        try write(try encoder.encode(config), to: paths.config, mode: 0o600)
        try write(Data(keyPEM.utf8), to: paths.authKey, mode: 0o600)
        try write(Data(xcconfig.utf8), to: paths.watchXcconfig, mode: 0o600)
        try write(
            try json(["mcpServers": ["claude-call": ["command": executable, "args": ["channel"]]]]),
            to: paths.mcpConfig, mode: 0o600)
        try write(
            try json(["hooks": ["Stop": [hook], "UserPromptSubmit": [hook], "PreToolUse": [questionHook]]]),
            to: paths.settings, mode: 0o600)
        try write(plist, to: paths.launchAgent, mode: 0o644)
    }

    private static func makeDirectory(_ url: URL, mode: Int?) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            if let mode { try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
        }
    }

    private static func write(_ data: Data, to url: URL, mode: Int) throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: mode]) else {
            throw ConfigError("\(url.path) を作れません")
        }
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        try data.write(to: url)
    }
}
