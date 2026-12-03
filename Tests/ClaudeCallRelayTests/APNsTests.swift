import ClaudeCallKit
import CryptoKit
import Foundation
import Testing

@testable import ClaudeCallRelay

@Suite("APNsTests")
struct APNsTests {
    final class FakeTransport: APNsTransport, @unchecked Sendable {
        let requests = Locked<[URLRequest]>([])
        let status = Locked(200)
        let body = Locked(Data())
        func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
            requests.update { $0.append(request) }
            return (status.get(), body.get())
        }
    }

    struct Rig {
        let paths: ConfigPaths
        let key = P256.Signing.PrivateKey()
        let transport = FakeTransport()
        let clock = FakeClock()
        let client: APNsClient

        init(environment: APNsEnvironment = .development, device: String? = "ab12cd34") throws {
            paths = try makeTemporaryPaths()
            if let device {
                try Data(#"{"token":"\#(device)"}"#.utf8).write(to: paths.device)
            }
            let config = Config(host: "h.example.invalid", port: 1, token: String(repeating: "ab", count: 32),
                                idleSeconds: 120, teamId: "TEAM123456", keyId: "KEY1234567", bundleId: "com.example.claudecall",
                                apnsEnvironment: environment)
            let clock = clock
            client = APNsClient(config: config, paths: paths, key: key, transport: transport, now: { clock.now() })
        }
    }

    private func decode(_ part: Substring) throws -> [String: Any] {
        var text = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        let data = try #require(Data(base64Encoded: text))
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func 要求の宛先とヘッダーと本文() async throws {
        let rig = try Rig()
        try await rig.client.ring(VoIPPushPayload(session: "s1", project: "app"))
        let request = try #require(rig.transport.requests.get().first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://api.sandbox.push.apple.com/3/device/ab12cd34")
        #expect(request.value(forHTTPHeaderField: "apns-push-type") == "voip")
        #expect(request.value(forHTTPHeaderField: "apns-topic") == "com.example.claudecall.voip")
        #expect(request.value(forHTTPHeaderField: "apns-priority") == "10")
        #expect(request.value(forHTTPHeaderField: "apns-expiration") == "0")
        #expect(request.value(forHTTPHeaderField: "authorization")?.hasPrefix("bearer ") == true)
        let bytes = try #require(request.httpBody)
        let body = try JSONDecoder().decode([String: String].self, from: bytes)
        #expect(body == ["session": "s1", "project": "app"])
    }

    @Test func 本番の環境では本番の宛先へ送る() async throws {
        let rig = try Rig(environment: .production)
        try await rig.client.ring(VoIPPushPayload(session: "s1", project: "app"))
        #expect(rig.transport.requests.get()[0].url?.host == "api.push.apple.com")
    }

    @Test func JWTはES256でテストの鍵の公開鍵で検証できる() throws {
        let rig = try Rig()
        let jwt = try rig.client.jwt()
        let parts = jwt.split(separator: ".")
        #expect(parts.count == 3)
        let header = try decode(parts[0])
        #expect(header["alg"] as? String == "ES256" && header["kid"] as? String == "KEY1234567")
        let claims = try decode(parts[1])
        #expect(claims["iss"] as? String == "TEAM123456")
        #expect(claims["iat"] as? Int == Int(rig.clock.now().timeIntervalSince1970))
        var signature = parts[2].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while signature.count % 4 != 0 { signature += "=" }
        let raw = try #require(Data(base64Encoded: signature))
        #expect(raw.count == 64)
        let valid = try rig.key.publicKey.isValidSignature(
            P256.Signing.ECDSASignature(rawRepresentation: raw), for: Data("\(parts[0]).\(parts[1])".utf8))
        #expect(valid)
    }

    @Test func JWTは50分ごとに作り直す() throws {
        let rig = try Rig()
        let first = try rig.client.jwt()
        rig.clock.advance(49 * 60)
        #expect(try rig.client.jwt() == first)
        rig.clock.advance(2 * 60)
        #expect(try rig.client.jwt() != first)
    }

    @Test func 端末が未登録なら送らず失敗する() async throws {
        let rig = try Rig(device: nil)
        await #expect(throws: ConfigError.self) { try await rig.client.ring(VoIPPushPayload(session: "s", project: "p")) }
        #expect(rig.transport.requests.get().isEmpty)
    }

    @Test func 端末トークンが16進でなければ送らず失敗する() async throws {
        let rig = try Rig(device: "../x")
        await #expect(throws: ConfigError.self) { try await rig.client.ring(VoIPPushPayload(session: "s", project: "p")) }
        #expect(rig.transport.requests.get().isEmpty)
    }

    @Test func APNsの失敗は理由つきで表に出す() async throws {
        let rig = try Rig()
        rig.transport.status.set(410)
        rig.transport.body.set(Data(#"{"reason":"Unregistered"}"#.utf8))
        do {
            try await rig.client.ring(VoIPPushPayload(session: "s", project: "p"))
            Issue.record("失敗するはず")
        } catch {
            #expect("\(error)".contains("410") && "\(error)".contains("Unregistered"))
        }
    }

    @Test func スリープ防止は有効の間だけpmsetに出る() throws {
        let name = "claude-call-test-\(UUID().uuidString.prefix(8))"
        let sleepGuard = SleepGuard(name: name)
        func assertions() throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            process.arguments = ["-g", "assertions"]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        sleepGuard.setActive(true)
        #expect(try assertions().contains(name))
        sleepGuard.setActive(false)
        #expect(try !assertions().contains(name))
    }
}
