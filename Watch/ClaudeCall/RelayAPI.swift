import ClaudeCallKit
import Foundation

/// 中継への通常の HTTPS 要求と、通話の WebSocket。
struct RelayAPI {
    let config: AppConfig

    private func request(_ path: String, query: [URLQueryItem] = [], scheme: String = "https") throws -> URLRequest {
        var components = URLComponents()
        components.scheme = scheme
        components.host = config.host
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw ConfigError(description: "接続先が不正です: \(config.host)") }
        var request = URLRequest(url: url)
        request.setValue(Wire.authorizationHeader(token: config.token), forHTTPHeaderField: "Authorization")
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ConfigError(description: "HTTP 以外の応答です") }
        guard (200..<300).contains(http.statusCode) else {
            throw ConfigError(description: "中継が \(http.statusCode) を返しました")
        }
        return data
    }

    func sessions() async throws -> [SessionInfo] {
        try JSONDecoder().decode([SessionInfo].self, from: try await send(request(Wire.sessionsPath)))
    }

    func registerDevice(token: String) async throws {
        var request = try request(Wire.devicePath)
        request.httpMethod = "PUT"
        request.httpBody = Data(token.utf8)
        _ = try await send(request)
    }

    func callSocket(session: String) throws -> URLSessionWebSocketTask {
        let request = try request(Wire.callPath, query: [URLQueryItem(name: Wire.callSessionQuery, value: session)], scheme: "wss")
        let task = URLSession.shared.webSocketTask(with: request)
        task.maximumMessageSize = Wire.maxBinaryMessageBytes
        return task
    }
}
