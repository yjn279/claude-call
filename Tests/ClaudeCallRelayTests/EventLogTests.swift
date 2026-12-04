import Foundation
import Testing

@testable import ClaudeCallRelay

@Suite struct EventLogTests {
    @Test func 通信の失敗の説明に端末トークンを含めない() async throws {
        let token = "deadbeefcafe0123456789"
        var request = URLRequest(url: URL(string: "http://127.0.0.1:1/3/device/\(token)")!)
        request.timeoutInterval = 2
        do {
            _ = try await URLSession.shared.data(for: request)
            Issue.record("接続できてしまいました")
        } catch {
            #expect("\(error)".contains(token))  // 素の説明には入っている
            #expect(!EventLog.describe(error).contains(token))
        }
        let injected = NSError(domain: NSURLErrorDomain, code: -1009,
                               userInfo: [NSURLErrorFailingURLStringErrorKey: "https://h/3/device/\(token)"])
        #expect(!EventLog.describe(injected).contains(token))
    }
}
