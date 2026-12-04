import Foundation

public struct PermissionPrompt: Equatable, Sendable {
    public let requestId: String
    public let toolName: String
    public let description: String
    public let inputPreview: String

    public init(requestId: String, toolName: String, description: String, inputPreview: String) {
        self.requestId = requestId
        self.toolName = toolName
        self.description = description
        self.inputPreview = inputPreview
    }
}

/// Watch に出す許可依頼の待ち行列。届いた順に 1 件ずつ見せ、上書きしない。
/// 見せる依頼が切り替わってから `settleInterval` の間は、答えを受け付けない（切り替わり直後の誤タップを防ぐ）。
public struct PermissionQueue: Sendable {
    public static let settleInterval: TimeInterval = 1

    public private(set) var prompts: [PermissionPrompt] = []
    private var shownSince: Date?

    public init() {}

    /// いま見せている依頼。
    public var current: PermissionPrompt? { prompts.first }

    public mutating func add(_ prompt: PermissionPrompt, now: Date) {
        guard !prompts.contains(where: { $0.requestId == prompt.requestId }) else { return }
        prompts.append(prompt)
        if prompts.count == 1 { shownSince = now }
    }

    public mutating func remove(requestId: String, now: Date) {
        let wasCurrent = current?.requestId == requestId
        prompts.removeAll { $0.requestId == requestId }
        if wasCurrent { shownSince = prompts.isEmpty ? nil : now }
    }

    public mutating func removeAll() {
        prompts = []
        shownSince = nil
    }

    public func canDecide(requestId: String, now: Date) -> Bool {
        guard current?.requestId == requestId, let shownSince else { return false }
        return now.timeIntervalSince(shownSince) >= Self.settleInterval
    }

    /// `requestId` がいま見せている依頼と一致し、切り替わりから間もなくないときだけ、その依頼を取り出す。
    public mutating func take(requestId: String, now: Date) -> PermissionPrompt? {
        guard canDecide(requestId: requestId, now: now), let prompt = current else { return nil }
        remove(requestId: requestId, now: now)
        return prompt
    }
}
