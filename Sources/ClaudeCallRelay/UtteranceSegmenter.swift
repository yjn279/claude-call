import Foundation

/// 認識結果の変化から「話し始め」と「1 回分の発話の終わり」を決める状態機械。
/// 時刻は引数で受け取るので、時計を差し替えて単体テストできる。
public struct UtteranceSegmenter: Sendable {
    /// 認識結果が変化しなくなってから発話を確定するまでの秒数。
    public let silence: TimeInterval
    private var text = ""
    /// 認識結果が最後に変化した時刻。発話の途中でなければ nil。
    public private(set) var lastChange: Date?

    public init(silence: TimeInterval = 1.0) {
        self.silence = silence
    }

    /// 発話の途中かどうか（最初の空でない結果を受けてから、確定または `finish` までの間）。
    public var isSpeaking: Bool { lastChange != nil }

    /// 認識結果の全文（確定分と最新の暫定分）を渡す。ひと続きの発話の最初の空でない結果なら true を返す。
    public mutating func update(text newText: String, at now: Date) -> Bool {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != text else { return false }
        let started = lastChange == nil
        text = trimmed
        lastChange = now
        return started
    }

    /// 最後の変化から `silence` 秒以上たっているか。
    public func isSilent(at now: Date) -> Bool {
        guard let lastChange else { return false }
        return now.timeIntervalSince(lastChange) >= silence
    }

    /// 最後の変化から `silence` 秒以上たっていれば、その時点の文を 1 件の発話として返す。
    public mutating func poll(at now: Date) -> String? {
        isSilent(at: now) ? take() : nil
    }

    /// 通話の終了などで、認識途中の発話をその場で確定する。
    public mutating func finish() -> String? {
        lastChange == nil ? nil : take()
    }

    private mutating func take() -> String {
        defer {
            text = ""
            lastChange = nil
        }
        return text
    }
}
