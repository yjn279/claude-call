import ClaudeCallKit
import CryptoKit
import Foundation

/// APNs への要求の送り先（実体は URLSession）。
protocol APNsTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (status: Int, body: Data)
}

struct URLSessionTransport: APNsTransport {
    func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let (body, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, body)
    }
}

/// VoIP プッシュを APNs へ送る（トークン方式。JWT は 50 分ごとに作り直す）。
final class APNsClient: Ringer, @unchecked Sendable {
    static let tokenLifetime: TimeInterval = 50 * 60

    private let config: Config
    private let paths: ConfigPaths
    private let key: P256.Signing.PrivateKey
    private let transport: APNsTransport
    private let now: @Sendable () -> Date
    private let cache = Locked<(token: String, issuedAt: Date)?>(nil)

    init(config: Config, paths: ConfigPaths, key: P256.Signing.PrivateKey, transport: APNsTransport,
         now: @escaping @Sendable () -> Date = { Date() })
    {
        self.config = config
        self.paths = paths
        self.key = key
        self.transport = transport
        self.now = now
    }

    var host: String {
        config.apnsEnvironment == .production ? "api.push.apple.com" : "api.sandbox.push.apple.com"
    }

    func ring(_ payload: VoIPPushPayload) async throws {
        let (status, body) = try await transport.send(try request(for: payload))
        guard status == 200 else {
            let reason = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["reason"] as? String
            EventLog.write("APNs 送信失敗: \(status)\(reason.map { "（\($0)）" } ?? "")")
            throw ConfigError("APNs が \(status) を返しました\(reason.map { "（\($0)）" } ?? "")")
        }
        EventLog.write("APNs 送信成功: \(status)")
    }

    func request(for payload: VoIPPushPayload) throws -> URLRequest {
        let token = try deviceToken()
        var request = URLRequest(url: URL(string: "https://\(host)/3/device/\(token)")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(payload)
        request.setValue("voip", forHTTPHeaderField: "apns-push-type")
        request.setValue("\(config.bundleId).voip", forHTTPHeaderField: "apns-topic")
        request.setValue("10", forHTTPHeaderField: "apns-priority")
        request.setValue("0", forHTTPHeaderField: "apns-expiration")
        request.setValue("bearer \(try jwt())", forHTTPHeaderField: "authorization")
        return request
    }

    private func deviceToken() throws -> String {
        struct Device: Decodable { var token: String }
        guard let data = FileManager.default.contents(atPath: paths.device.path) else {
            throw ConfigError("端末が未登録です（\(paths.device.path) がありません）")
        }
        let token = try JSONDecoder().decode(Device.self, from: data).token
        guard !token.isEmpty, token.allSatisfy(\.isHexDigit) else {
            throw ConfigError("\(paths.device.path) の端末トークンが 16 進ではありません")
        }
        return token
    }

    func jwt() throws -> String {
        let current = now()
        if let cached = cache.get(), current.timeIntervalSince(cached.issuedAt) < Self.tokenLifetime {
            return cached.token
        }
        let encode = { (object: [String: Any]) throws -> String in
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).base64URL
        }
        let input =
            try encode(["alg": "ES256", "kid": config.keyId]) + "."
            + encode(["iss": config.teamId, "iat": Int(current.timeIntervalSince1970)])
        let token = input + "." + (try key.signature(for: Data(input.utf8))).rawRepresentation.base64URL
        cache.set((token, current))
        return token
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
