import Foundation
import Testing

@testable import ClaudeCallKit

struct PermissionQueueTests {
    private let start = Date(timeIntervalSince1970: 1_000)

    private func prompt(_ id: String) -> PermissionPrompt {
        PermissionPrompt(requestId: id, toolName: "Bash", description: "説明", inputPreview: "rm \(id)")
    }

    @Test func 複数の依頼は上書きせず届いた順に並ぶ() {
        var queue = PermissionQueue()
        queue.add(prompt("aaaaa"), now: start)
        queue.add(prompt("bbbbb"), now: start)
        #expect(queue.prompts.map(\.requestId) == ["aaaaa", "bbbbb"])
        #expect(queue.current?.requestId == "aaaaa")
    }

    @Test func 同じ依頼は重ねない() {
        var queue = PermissionQueue()
        queue.add(prompt("aaaaa"), now: start)
        queue.add(prompt("aaaaa"), now: start)
        #expect(queue.prompts.count == 1)
    }

    @Test func 見せている依頼と違うrequestIdでは取り出せない() {
        var queue = PermissionQueue()
        queue.add(prompt("aaaaa"), now: start)
        queue.add(prompt("bbbbb"), now: start)
        let later = start.addingTimeInterval(5)
        #expect(queue.take(requestId: "bbbbb", now: later) == nil)
        #expect(queue.take(requestId: "zzzzz", now: later) == nil)
        #expect(queue.prompts.count == 2)
    }

    @Test func 表示から待ち時間のあいだは取り出せない() {
        var queue = PermissionQueue()
        queue.add(prompt("aaaaa"), now: start)
        #expect(queue.take(requestId: "aaaaa", now: start.addingTimeInterval(0.5)) == nil)
        #expect(queue.take(requestId: "aaaaa", now: start.addingTimeInterval(1))?.requestId == "aaaaa")
    }

    @Test func 答えると次の依頼に切り替わり再び待ち時間が入る() {
        var queue = PermissionQueue()
        queue.add(prompt("aaaaa"), now: start)
        queue.add(prompt("bbbbb"), now: start)
        let answered = start.addingTimeInterval(3)
        #expect(queue.take(requestId: "aaaaa", now: answered) != nil)
        #expect(queue.current?.requestId == "bbbbb")
        #expect(queue.take(requestId: "bbbbb", now: answered.addingTimeInterval(0.2)) == nil)
        #expect(queue.take(requestId: "bbbbb", now: answered.addingTimeInterval(1)) != nil)
        #expect(queue.current == nil)
    }

    @Test func 見せている依頼が閉じられると次へ切り替わり待ち時間が入る() {
        var queue = PermissionQueue()
        queue.add(prompt("aaaaa"), now: start)
        queue.add(prompt("bbbbb"), now: start)
        let closed = start.addingTimeInterval(3)
        queue.remove(requestId: "aaaaa", now: closed)
        #expect(!queue.canDecide(requestId: "bbbbb", now: closed.addingTimeInterval(0.2)))
        #expect(queue.canDecide(requestId: "bbbbb", now: closed.addingTimeInterval(1)))
    }

    @Test func 待っている依頼が閉じられても表示中の依頼の待ち時間は変わらない() {
        var queue = PermissionQueue()
        queue.add(prompt("aaaaa"), now: start)
        queue.add(prompt("bbbbb"), now: start)
        queue.remove(requestId: "bbbbb", now: start.addingTimeInterval(2))
        #expect(queue.canDecide(requestId: "aaaaa", now: start.addingTimeInterval(2)))
    }
}
