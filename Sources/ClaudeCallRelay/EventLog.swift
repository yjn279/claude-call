import Foundation

/// 出来事の記録。1 出来事 1 行で、時刻を付けて標準エラーへ出す（LaunchAgent では relay.log に入る）。
/// 秘密（Bearer トークン、APNs 鍵、端末トークン）は渡さない。
enum EventLog {
    private static let lock = NSLock()
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    static func write(_ text: String) {
        lock.withLock {
            FileHandle.standardError.write(Data("\(formatter.string(from: Date())) \(text)\n".utf8))
        }
    }

    /// 本文の先頭だけを、1 行に収めて返す。
    static func preview(_ text: String, limit: Int = 30) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > limit ? "\(line.prefix(limit))…（\(line.count) 文字）" : line
    }

    /// 失敗の説明。URL を含む情報（APNs の送信先は端末トークンを含む）は載せない。
    static func describe(_ error: Error) -> String {
        if error is ConfigError { return "\(error)" }
        let ns = error as NSError
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }

    /// セッション ID の先頭 8 文字。
    static func short(_ id: String) -> String { String(id.prefix(8)) }
}
