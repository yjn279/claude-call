import ClaudeCallKit
import Foundation
import Testing

@testable import ClaudeCallRelay

@Suite("SwitchboardTests")
struct SwitchboardTests {
    /// 登録表・差し替えの離席の材料・着信の送信部・時計をつないだ一式。
    final class Rig {
        let registry = SessionRegistry()
        let activity = FakeActivity()
        let ringer = FakeRinger()
        let clock = FakeClock()
        let switchboard: Switchboard
        private var connections: [LocalConnection] = []

        init() {
            let clock = clock
            switchboard = Switchboard(registry: registry, activity: activity, ringer: ringer, idleSeconds: 120,
                                      now: { clock.now() })
        }

        func session(_ pid: Int32, _ directory: String) -> String {
            var fds: [Int32] = [0, 0]
            precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            close(fds[1])
            let connection = LocalConnection(fd: fds[0])
            connections.append(connection)
            return registry.register(pid: pid, projectDirectory: directory, connection: connection)
        }

        func goAway() { activity.idle.set(300) }
        func comeBack() { activity.idle.set(0) }

        func stop(_ session: String, _ text: String = "終わりました") {
            switchboard.handle(.stopped(session: session, text: text, closedPermissions: []))
        }

        func permission(_ session: String, _ requestId: String = "abcde") {
            let permission = SessionRegistry.PendingPermission(requestId: requestId, toolName: "Bash", description: "d",
                                                               inputPreview: "p")
            registry.update(id: session) { $0.permissions.append(permission) }
            switchboard.handle(.permissionRequested(session: session, permission))
        }

        /// Stop が届いたときの登録表の状態（許可依頼は片付く）。
        func stopClosingPermissions(_ session: String) {
            registry.update(id: session) { $0.permissions = [] }
            switchboard.handle(.stopped(session: session, text: nil, closedPermissions: ["abcde"]))
        }

        /// 着信がちょうど `count` 回になるのを待つ（スレッドを塞がない）。
        func rung(_ count: Int) async -> Bool {
            for _ in 0..<500 where ringer.rung.count != count { try? await Task.sleep(for: .milliseconds(10)) }
            return ringer.rung.count == count
        }

        func notRung() async -> Bool { await notRungMore(than: 0) }
    }

    @Test func PCの前では応答を捨て鳴らさない() async {
        let rig = Rig()
        let id = rig.session(1, "/w/app")
        rig.stop(id)
        rig.switchboard.tick()
        #expect(await rig.notRung())
        rig.goAway()
        rig.switchboard.tick()
        #expect(await rig.notRung())  // 捨てられている
        #expect(rig.switchboard.callStarted(session: id).isEmpty)
    }

    @Test func 離席中は応答を保留して相手名で1回鳴らす() async {
        let rig = Rig()
        let id = rig.session(1, "/w/app")
        rig.goAway()
        rig.stop(id, "# 結果\nできました")
        #expect(await rig.rung(1))
        #expect(rig.ringer.rung[0] == VoIPPushPayload(session: id, project: "app"))
        #expect(rig.switchboard.callStarted(session: id) == ["結果\nできました"])
    }

    @Test func 空の応答は保留しない() async {
        let rig = Rig()
        let id = rig.session(1, "/w/app")
        rig.goAway()
        rig.stop(id, "")
        rig.switchboard.handle(.stopped(session: id, text: nil, closedPermissions: []))
        #expect(rig.switchboard.callStarted(session: id).isEmpty)
        #expect(await rig.notRung())
    }

    @Test func 着信は60秒以上あけ1項目につき1回だけ() async {
        let rig = Rig()
        let a = rig.session(1, "/w/a")
        let b = rig.session(2, "/w/b")
        rig.goAway()
        rig.stop(a)
        #expect(await rig.rung(1))
        rig.clock.advance(10)
        rig.stop(b)
        rig.switchboard.tick()
        #expect(await rig.notRungMore(than: 1))
        rig.clock.advance(51)  // 前回から 61 秒
        rig.switchboard.tick()
        #expect(await rig.rung(2))
        #expect(rig.ringer.rung[1].project == "b")
        rig.clock.advance(600)
        rig.switchboard.tick()
        #expect(await rig.notRungMore(than: 2))  // どの項目も通知済み
    }

    @Test func 最も古い項目を持つセッションから鳴らす() async {
        let rig = Rig()
        let a = rig.session(1, "/w/a")
        let b = rig.session(2, "/w/b")
        rig.permission(b, "bbbbb")  // 先に届いたのは b
        rig.clock.advance(5)
        rig.permission(a, "aaaaa")
        rig.goAway()
        rig.switchboard.tick()
        #expect(await rig.rung(1))
        #expect(rig.ringer.rung[0].project == "b")
        rig.clock.advance(61)
        rig.switchboard.tick()
        #expect(await rig.rung(2))
        #expect(rig.ringer.rung[1].project == "a")
    }

    @Test func PCの前では許可依頼を保留し離席に変わった時点で鳴る() async {
        let rig = Rig()
        let id = rig.session(1, "/w/app")
        rig.permission(id)
        rig.switchboard.tick()
        #expect(await rig.notRung())
        rig.goAway()
        rig.switchboard.tick()
        #expect(await rig.rung(1))
    }

    @Test func PCの前に戻ると保留中の応答を捨てる() async {
        let rig = Rig()
        let id = rig.session(1, "/w/app")
        rig.goAway()
        rig.stop(id)
        #expect(await rig.rung(1))
        rig.comeBack()
        rig.switchboard.tick()
        #expect(rig.switchboard.callStarted(session: id).isEmpty)
    }

    @Test func Stopが届くと保留中の許可依頼を破棄する() async {
        let rig = Rig()
        let id = rig.session(1, "/w/app")
        rig.permission(id)
        rig.stopClosingPermissions(id)
        rig.goAway()
        rig.switchboard.tick()
        #expect(await rig.notRung())
    }

    @Test func セッションが終わると保留を捨てる() async {
        let rig = Rig()
        let id = rig.session(1, "/w/app")
        rig.permission(id)
        _ = rig.registry.unregister(connection: rig.registry.session(id: id)!.connection)
        rig.switchboard.handle(.ended(session: id))
        rig.goAway()
        rig.switchboard.tick()
        #expect(await rig.notRung())
    }

    @Test func 画面ロックは離席() async {
        let rig = Rig()
        let id = rig.session(1, "/w/app")
        rig.activity.locked.set(true)
        rig.stop(id)
        #expect(await rig.rung(1))
    }

    @Test func 操作の後に始めた通話の後は操作の無い時間が短くても離席() async {
        let rig = Rig()
        let id = rig.session(1, "/w/app")
        rig.activity.idle.set(10)  // 10 秒前に操作した
        _ = rig.switchboard.callStarted(session: id)
        rig.switchboard.callEnded()
        rig.clock.advance(5)
        rig.activity.idle.set(15)  // 通話の前の操作のまま
        rig.stop(id)
        #expect(await rig.rung(1))
        rig.activity.idle.set(0)  // Mac を操作した
        rig.clock.advance(1)
        rig.switchboard.tick()
        rig.stop(id, "もう一件")
        rig.clock.advance(100)
        rig.switchboard.tick()
        #expect(await rig.notRungMore(than: 1))
    }

    @Test func 通話中は鳴らさず別のセッションの出来事は通知済みにする() async {
        let rig = Rig()
        let a = rig.session(1, "/w/a")
        let b = rig.session(2, "/w/b")
        rig.goAway()
        _ = rig.switchboard.callStarted(session: a)
        rig.stop(a, "通話中のセッションの応答")  // その場で読まれるので保留しない
        rig.stop(b, "別のセッションの応答")
        rig.permission(b)
        rig.clock.advance(100)
        rig.switchboard.tick()
        #expect(await rig.notRung())
        rig.switchboard.callEnded()
        rig.clock.advance(100)
        rig.switchboard.tick()
        #expect(await rig.notRung())  // 通知済み
        #expect(rig.switchboard.callStarted(session: a).isEmpty)
        #expect(rig.switchboard.callStarted(session: b) == ["別のセッションの応答"])
    }

    @Test func 通話開始で保留中の応答を古い順に渡し一度だけ読む() async {
        let rig = Rig()
        let id = rig.session(1, "/w/app")
        rig.goAway()
        rig.stop(id, "一件目")
        rig.stop(id, "二件目")
        #expect(rig.switchboard.callStarted(session: id) == ["一件目", "二件目"])
        rig.switchboard.callEnded()
        #expect(rig.switchboard.callStarted(session: id).isEmpty)
    }

    @Test func AskUserQuestionは通話中か離席中だけ拒否する() async {
        let rig = Rig()
        let a = rig.session(1, "/w/a")
        let b = rig.session(2, "/w/b")
        #expect(!rig.switchboard.shouldDenyQuestion(session: a))
        _ = rig.switchboard.callStarted(session: a)
        #expect(rig.switchboard.shouldDenyQuestion(session: a))
        #expect(!rig.switchboard.shouldDenyQuestion(session: b))  // 通話中でも PC の前なら別のセッションは通常どおり
        rig.switchboard.callEnded()
        rig.activity.idle.set(300)
        #expect(rig.switchboard.shouldDenyQuestion(session: b))
        rig.activity.idle.set(0)
        rig.clock.advance(1)
        #expect(!rig.switchboard.shouldDenyQuestion(session: b))
    }
}

extension SwitchboardTests.Rig {
    /// 着信が増えていない（時間をおいて確かめる）。
    func notRungMore(than count: Int) async -> Bool {
        try? await Task.sleep(for: .milliseconds(150))
        return ringer.rung.count == count
    }
}
