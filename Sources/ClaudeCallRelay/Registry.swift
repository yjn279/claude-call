import ClaudeCallKit
import Foundation

/// 登録されているセッションの表。claude の PID ごとに 1 つ。
final class SessionRegistry: @unchecked Sendable {
    /// 答えを待っている許可依頼。
    struct PendingPermission: Equatable, Sendable {
        let requestId: String
        let toolName: String
        let description: String
        let inputPreview: String
    }

    struct Session {
        let id: String
        let pid: Int32
        let project: String
        let connection: LocalConnection
        var busy = false
        var lastResponse: String?
        var permissions: [PendingPermission] = []
    }

    private var entries: [Session] = []
    private let lock = NSLock()

    /// 登録する。同じ PID の古い登録は置き換え、その接続を閉じる。プロジェクト名はディレクトリ名で、重複は「名前 2」のように番号を付ける。
    func register(pid: Int32, projectDirectory: String, connection: LocalConnection) -> String {
        let id = UUID().uuidString.lowercased()
        let replaced: LocalConnection? = lock.withLock {
            let old = entries.firstIndex { $0.pid == pid }.map { entries.remove(at: $0).connection }
            let base = URL(fileURLWithPath: projectDirectory).lastPathComponent
            var name = base
            var number = 2
            while entries.contains(where: { $0.project == name }) {
                name = "\(base) \(number)"
                number += 1
            }
            entries.append(Session(id: id, pid: pid, project: name, connection: connection))
            return old
        }
        replaced?.send(LocalMessage(.replaced))
        replaced?.close()
        return id
    }

    /// 接続に結び付いたセッションを消し、消したセッションを返す。
    @discardableResult
    func unregister(connection: LocalConnection) -> Session? {
        lock.withLock {
            entries.firstIndex { $0.connection === connection }.map { entries.remove(at: $0) }
        }
    }

    func sessionInfos() -> [SessionInfo] {
        lock.withLock {
            entries.map { SessionInfo(id: $0.id, project: $0.project, busy: $0.busy, pending: $0.permissions.count) }
        }
    }

    func session(for connection: LocalConnection) -> Session? {
        lock.withLock { entries.first { $0.connection === connection } }
    }

    func session(id: String) -> Session? {
        lock.withLock { entries.first { $0.id == id } }
    }

    /// 祖先 PID の並び（近い順）のうち、最も近い登録済みの claude のセッション。
    func session(matchingAncestors ancestors: [Int32]) -> Session? {
        lock.withLock {
            for pid in ancestors {
                if let entry = entries.first(where: { $0.pid == pid }) { return entry }
            }
            return nil
        }
    }

    /// 保留中の許可依頼を取り除く。保留中だったときだけ true（答えは 1 回しか通らない）。
    func removePermission(requestId: String, sessionID: String) -> Bool {
        lock.withLock {
            guard let index = entries.firstIndex(where: { $0.id == sessionID }),
                let found = entries[index].permissions.firstIndex(where: { $0.requestId == requestId })
            else { return false }
            entries[index].permissions.remove(at: found)
            return true
        }
    }

    func update(id: String, _ change: (inout Session) -> Void) {
        lock.withLock {
            if let index = entries.firstIndex(where: { $0.id == id }) { change(&entries[index]) }
        }
    }
}
