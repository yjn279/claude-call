import Foundation

/// Stop の本文を読み上げ向けの文に整える。
public enum SpeechText {
    public static let codeOmitted = "（コードは省略）"
    public static let urlOmitted = "（URL）"

    /// 整形した文を返す。読み上げるものが無ければ空文字列。
    public static func format(_ markdown: String) -> String {
        var s = markdown.replacing(/```[\s\S]*?(```|$)/, with: "\n\(codeOmitted)\n")
        s = s.replacing(/\[([^\]]*)\]\(https?:[^)\s]*\)/) { String($0.1) }
        s = s.replacing(/https?:\/\/[^\s)）」』>\]]+/, with: urlOmitted)
        s = s.replacing(/`([^`\n]*)`/) { String($0.1) }
        s = s.replacing(/(\*\*|__)(.+?)\1/) { String($0.2) }
        s = s.replacing(/\*([^*\s][^*\n]*)\*/) { String($0.1) }

        let lines = s.split(separator: "\n", omittingEmptySubsequences: false).compactMap { raw -> String? in
            var line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.contains(/^\|?[\s:|-]+\|?$/), line.contains("-") { return nil }
            if line.hasPrefix("|") || line.hasSuffix("|") {
                line = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }.joined(separator: "、")
            }
            line = line.replacing(/^#{1,6}\s+/, with: "")
            line = line.replacing(/^>\s?/, with: "")
            line = line.replacing(/^[-*+]\s+/, with: "")
            line = line.trimmingCharacters(in: .whitespaces)
            return line.isEmpty ? nil : line
        }
        return lines.joined(separator: "\n")
    }
}
