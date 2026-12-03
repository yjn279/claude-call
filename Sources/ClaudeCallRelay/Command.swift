import Foundation

/// `claude-call` のサブコマンド。
public enum Command: String, CaseIterable, Sendable {
    case setup
    case relay
    case channel
    case hook

    public var summary: String {
        switch self {
        case .setup: "設定・鍵・LaunchAgent を書き出す"
        case .relay: "Mac 常駐の中継を起動する"
        case .channel: "Claude Code に接続するチャネル（MCP stdio サーバー）を起動する"
        case .hook: "Claude Code のフックとして出来事を中継へ伝える"
        }
    }

    public static var help: String {
        let lines = allCases.map { "  \($0.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0))\($0.summary)" }
        return (["使い方: claude-call <サブコマンド>", "", "サブコマンド:"] + lines + ["", "  --help  この一覧を表示する"]).joined(separator: "\n")
    }

    /// 引数を解釈して実行し、終了コードを返す。
    public static func run(arguments: [String]) -> Int32 {
        guard let first = arguments.first else {
            FileHandle.standardError.write(Data((help + "\n").utf8))
            return 1
        }
        if first == "--help" || first == "-h" {
            print(help)
            return 0
        }
        guard let command = Command(rawValue: first) else {
            FileHandle.standardError.write(Data("不明なサブコマンド: \(first)\n\(help)\n".utf8))
            return 1
        }
        switch command {
        case .setup:
            do {
                try Setup.run(arguments: Array(arguments.dropFirst()))
                return 0
            } catch {
                FileHandle.standardError.write(Data("setup: \(error)\n".utf8))
                return 1
            }
        case .relay:
            return Relay.run(arguments: Array(arguments.dropFirst()))
        case .hook:
            return Hook.run(arguments: Array(arguments.dropFirst()), input: FileHandle.standardInput.readDataToEndOfFile())
        case .channel:
            FileHandle.standardError.write(Data("\(command.rawValue): 未実装\n".utf8))
            return 1
        }
    }
}
