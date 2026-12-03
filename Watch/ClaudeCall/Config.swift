import Foundation

struct ConfigError: Error, CustomStringConvertible {
    var description: String
}

/// Info.plist に埋め込まれた接続先とトークン。
struct AppConfig {
    let host: String
    let token: String

    static func load() throws -> AppConfig {
        let host = try value("ClaudeCallHost", name: "CLAUDE_CALL_HOST")
        let token = try value("ClaudeCallToken", name: "CLAUDE_CALL_TOKEN")
        return AppConfig(host: host, token: token)
    }

    private static func value(_ key: String, name: String) throws -> String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: key) as? String) ?? ""
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.hasPrefix("$(") else {
            throw ConfigError(description: "\(name) が未設定です。claude-call setup を実行して Watch アプリをビルドし直してください。")
        }
        return value
    }
}
