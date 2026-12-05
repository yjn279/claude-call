import ClaudeCallKit
import Foundation

/// Mac の操作状況（離席の判定の材料）。
protocol MacActivity: Sendable {
    /// 最後にキーボードやマウスを操作してからの秒数。
    func idleSeconds() -> TimeInterval
    func isScreenLocked() -> Bool
}

/// 端末を鳴らす（実体は APNs の VoIP プッシュ）。
protocol Ringer: Sendable {
    func ring(_ payload: VoIPPushPayload) async throws
}

/// 離席の判定、応答と許可依頼の保留、着信の判断。
/// 状態は 1 つの鍵で守り、時計と離席の材料は差し替えられる。
final class Switchboard: @unchecked Sendable {
    /// 着信同士のあける秒数。
    static let ringInterval: TimeInterval = 60
    static let denyReason = "Apple Watch で通話中か、Mac から離席中です。選択肢の画面は使わず、文章で質問してターンを終えてください。"

    /// 保留中の項目。応答なら `text`、許可依頼なら `permissionId` を持つ。追加した順に古い。
    private struct Item {
        let session: String
        let permissionId: String?
        let text: String?
        var notified: Bool
    }

    private let registry: SessionRegistry
    private let activity: MacActivity
    private let ringer: Ringer
    private let idleSeconds: TimeInterval
    private let now: @Sendable () -> Date

    private let lock = NSLock()
    private var items: [Item] = []
    private var wasAway = false
    private var lastRing: Date?
    private var lastSkip: String?
    private var callSession: String?
    private var lastCallStart: Date?
    private var poller: Task<Void, Never>?

    init(registry: SessionRegistry, activity: MacActivity, ringer: Ringer, idleSeconds: Int,
         now: @escaping @Sendable () -> Date = { Date() })
    {
        self.registry = registry
        self.activity = activity
        self.ringer = ringer
        self.idleSeconds = TimeInterval(idleSeconds)
        self.now = now
    }

    /// 離席の判定を定期的に行う。
    func start(interval: TimeInterval) {
        poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                self?.tick()
            }
        }
    }

    func stop() { poller?.cancel() }

    func tick() {
        lock.withLock { ringIfDue(away: refresh()) }
    }

    /// セッションの出来事を受ける。離席中の応答は保留し、許可依頼は常に保留する。
    func handle(_ event: SessionEvent) {
        lock.withLock {
            let away = refresh()
            switch event {
            case let .stopped(session, text, _):
                let formatted = SpeechText.format(text ?? "")
                if away, !formatted.isEmpty, callSession != session {
                    items.append(Item(session: session, permissionId: nil, text: formatted, notified: callSession != nil))
                }
            case let .permissionRequested(session, permission):
                items.append(Item(session: session, permissionId: permission.requestId, text: nil, notified: callSession != nil))
            case .promptSubmitted, .registered, .ended:
                break
            }
            ringIfDue(away: away)
        }
    }

    /// 通話が始まる。保留中の応答（古い順）を渡して保留から外し、許可依頼は通知済みにする。
    func callStarted(session: String) -> [String] {
        lock.withLock {
            _ = refresh()
            callSession = session
            lastCallStart = now()
            var texts: [String] = []
            items = items.compactMap { item in
                guard item.session == session else { return item }
                if let text = item.text {
                    texts.append(text)
                    return nil
                }
                var kept = item
                kept.notified = true
                return kept
            }
            return texts
        }
    }

    func callEnded() {
        lock.withLock { callSession = nil }
    }

    /// AskUserQuestion を拒否すべきか。そのセッションと通話中か、離席中のとき。
    func shouldDenyQuestion(session: String) -> Bool {
        lock.withLock {
            let away = refresh()
            return callSession == session || away
        }
    }

    // MARK: 判断（鍵を持った状態で呼ぶ）

    private func isAway() -> Bool {
        let idle = activity.idleSeconds()
        if idle >= idleSeconds || activity.isScreenLocked() { return true }
        // Mac を最後に操作した後に、Watch の通話が始まっている。
        if let start = lastCallStart, now().addingTimeInterval(-idle) < start { return true }
        return false
    }

    /// 離席の判定を更新する。PC の前に戻ったら保留中の応答を捨て、もう無い項目も取り除く。
    private func refresh() -> Bool {
        let away = isAway()
        if wasAway, !away { items.removeAll { $0.text != nil } }
        if away != wasAway {
            EventLog.write("離席判定: \(away ? "離席" : "在席")（操作から \(Int(activity.idleSeconds())) 秒、ロック \(activity.isScreenLocked() ? "中" : "なし")）")
        }
        wasAway = away
        items.removeAll { item in
            guard let session = registry.session(id: item.session) else { return true }
            guard let id = item.permissionId else { return false }
            return !session.permissions.contains { $0.requestId == id }
        }
        return away
    }

    /// 鳴らさなかった理由を、変わったときだけ記録する（離席判定の周期ごとには出さない）。
    private func skip(_ reason: String) {
        guard reason != lastSkip else { return }
        lastSkip = reason
        EventLog.write("着信: 鳴らしません（\(reason)）")
    }

    private func ringIfDue(away: Bool) {
        guard away else { return skip("在席中") }
        guard callSession == nil else { return skip("通話中") }
        let current = now()
        if let last = lastRing, current.timeIntervalSince(last) < Self.ringInterval {
            return skip("前回の着信から \(Int(Self.ringInterval)) 秒以内")
        }
        guard let oldest = items.first(where: { !$0.notified }),
            let session = registry.session(id: oldest.session)
        else { return skip("未通知の項目なし") }
        for index in items.indices where items[index].session == oldest.session { items[index].notified = true }
        lastRing = current
        lastSkip = nil
        EventLog.write("着信: \(session.project) を鳴らします")
        let payload = VoIPPushPayload(session: session.id, project: session.project)
        let ringer = ringer
        Task {
            do {
                try await ringer.ring(payload)
            } catch {
                EventLog.write("着信: 送れませんでした: \(EventLog.describe(error))")
            }
        }
    }
}
