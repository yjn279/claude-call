import Foundation

/// 設定の失敗。理由をそのまま表示する。
public struct ConfigError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// `~/.config/claude-call/` 以下のファイルの場所。
public struct ConfigPaths: Sendable {
    public let home: URL

    public init(home: URL) { self.home = home }

    /// 環境変数 HOME から作る。無ければエラー。
    public static func fromEnvironment() throws -> ConfigPaths {
        guard let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty else {
            throw ConfigError("環境変数 HOME が設定されていません")
        }
        return ConfigPaths(home: URL(fileURLWithPath: home, isDirectory: true))
    }

    public var directory: URL { home.appendingPathComponent(".config/claude-call", isDirectory: true) }
    public var config: URL { directory.appendingPathComponent("config.json") }
    public var authKey: URL { directory.appendingPathComponent("AuthKey.p8") }
    public var watchXcconfig: URL { directory.appendingPathComponent("watch.xcconfig") }
    public var mcpConfig: URL { directory.appendingPathComponent("mcp.json") }
    public var settings: URL { directory.appendingPathComponent("settings.json") }
    public var device: URL { directory.appendingPathComponent("device.json") }
    public var socket: URL { directory.appendingPathComponent("relay.sock") }
    public var launchAgent: URL { home.appendingPathComponent("Library/LaunchAgents/\(Config.launchAgentLabel).plist") }
    public var logDirectory: URL { home.appendingPathComponent("Library/Logs/claude-call", isDirectory: true) }

    /// 0600 であるべきファイル（存在するものだけ検査する）。
    var secretFiles: [URL] { [config, authKey, watchXcconfig, mcpConfig, settings, device] }
}

public enum APNsEnvironment: String, Codable, Sendable {
    case development
    case production
}

/// `config.json` の内容。
public struct Config: Codable, Equatable, Sendable {
    public static let launchAgentLabel = "com.claude-call.relay"
    public static let defaultPort = 8765
    public static let defaultIdleSeconds = 120

    public var host: String
    public var port: Int
    public var token: String
    public var idleSeconds: Int
    public var teamId: String
    public var keyId: String
    public var bundleId: String
    public var apnsEnvironment: APNsEnvironment

    /// 設定を読み、権限と必須の値を検査する。外れていれば理由付きで失敗する（自動では直さない）。
    public static func load(paths: ConfigPaths) throws -> Config {
        try requireMode(paths.directory, 0o700)
        for file in paths.secretFiles where FileManager.default.fileExists(atPath: file.path) {
            try requireMode(file, 0o600)
        }
        guard FileManager.default.fileExists(atPath: paths.config.path) else {
            throw ConfigError("\(paths.config.path) がありません。claude-call setup を実行してください")
        }
        guard FileManager.default.fileExists(atPath: paths.authKey.path) else {
            throw ConfigError("\(paths.authKey.path) がありません")
        }
        let config: Config
        do {
            config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: paths.config))
        } catch let DecodingError.keyNotFound(key, _) {
            throw ConfigError("\(paths.config.path): 必須の値 \(key.stringValue) がありません")
        } catch {
            throw ConfigError("\(paths.config.path) を読めません: \(error)")
        }
        try config.validate(configPath: paths.config.path)
        return config
    }

    func validate(configPath: String) throws {
        func fail(_ message: String) -> ConfigError { ConfigError("\(configPath): \(message)") }
        for (name, value) in [("host", host), ("teamId", teamId), ("keyId", keyId), ("bundleId", bundleId)]
        where value.isEmpty {
            throw fail("\(name) が空です")
        }
        guard (1...65535).contains(port) else { throw fail("port は 1〜65535 にしてください") }
        guard idleSeconds > 0 else { throw fail("idleSeconds は正の整数にしてください") }
        guard token.count == 64, token.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
            throw fail("token は 16 進 64 文字にしてください")
        }
    }

    private static func requireMode(_ url: URL, _ expected: Int) throws {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            throw ConfigError("\(url.path) を調べられません: \(error.localizedDescription)")
        }
        let mode = (attributes[.posixPermissions] as? Int ?? -1) & 0o777
        guard mode == expected else {
            throw ConfigError("\(url.path) の権限が \(String(mode, radix: 8)) です。\(String(expected, radix: 8)) にしてください")
        }
    }
}
