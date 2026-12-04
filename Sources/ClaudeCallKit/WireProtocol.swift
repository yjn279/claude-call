import Foundation

/// Watch と中継の通信の取り決め。
public enum Wire {
    public static let sessionsPath = "/sessions"
    public static let devicePath = "/device"
    public static let callPath = "/call"
    public static let callSessionQuery = "session"

    /// WebSocket のバイナリメッセージ 1 件あたりの上限。
    public static let maxBinaryMessageBytes = 64 * 1024

    public static func authorizationHeader(token: String) -> String { "Bearer \(token)" }
}

/// `GET /sessions` の要素。
public struct SessionInfo: Codable, Equatable, Sendable {
    public var id: String
    public var project: String
    public var busy: Bool
    public var pending: Int

    public init(id: String, project: String, busy: Bool, pending: Int) {
        self.id = id
        self.project = project
        self.busy = busy
        self.pending = pending
    }
}

/// VoIP プッシュの本文。応答の本文は載せない。
public struct VoIPPushPayload: Codable, Equatable, Sendable {
    public var session: String
    public var project: String

    public init(session: String, project: String) {
        self.session = session
        self.project = project
    }
}

public enum Speaker: String, Codable, Sendable {
    case user
    case claude
}

public enum PermissionBehavior: String, Codable, Sendable {
    case allow
    case deny
}

/// 中継から Watch へのテキストメッセージ。
public enum RelayMessage: Codable, Equatable, Sendable {
    case caption(speaker: Speaker, text: String)
    case flush
    case permission(requestId: String, toolName: String, description: String, inputPreview: String)
    case permissionClosed(requestId: String)

    private enum CodingKeys: String, CodingKey {
        case type, speaker, text, requestId, toolName, description, inputPreview
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "caption":
            self = .caption(speaker: try c.decode(Speaker.self, forKey: .speaker),
                            text: try c.decode(String.self, forKey: .text))
        case "flush":
            self = .flush
        case "permission":
            self = .permission(requestId: try c.decode(String.self, forKey: .requestId),
                               toolName: try c.decode(String.self, forKey: .toolName),
                               description: try c.decode(String.self, forKey: .description),
                               inputPreview: try c.decode(String.self, forKey: .inputPreview))
        case "permissionClosed":
            self = .permissionClosed(requestId: try c.decode(String.self, forKey: .requestId))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c,
                                                   debugDescription: "unknown type: \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .caption(speaker, text):
            try c.encode("caption", forKey: .type)
            try c.encode(speaker, forKey: .speaker)
            try c.encode(text, forKey: .text)
        case .flush:
            try c.encode("flush", forKey: .type)
        case let .permission(requestId, toolName, description, inputPreview):
            try c.encode("permission", forKey: .type)
            try c.encode(requestId, forKey: .requestId)
            try c.encode(toolName, forKey: .toolName)
            try c.encode(description, forKey: .description)
            try c.encode(inputPreview, forKey: .inputPreview)
        case let .permissionClosed(requestId):
            try c.encode("permissionClosed", forKey: .type)
            try c.encode(requestId, forKey: .requestId)
        }
    }
}

/// Watch から中継へのテキストメッセージ。
public enum WatchMessage: Codable, Equatable, Sendable {
    case permissionDecision(requestId: String, behavior: PermissionBehavior)

    private enum CodingKeys: String, CodingKey {
        case type, requestId, behavior
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "permissionDecision":
            self = .permissionDecision(requestId: try c.decode(String.self, forKey: .requestId),
                                       behavior: try c.decode(PermissionBehavior.self, forKey: .behavior))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c,
                                                   debugDescription: "unknown type: \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .permissionDecision(requestId, behavior):
            try c.encode("permissionDecision", forKey: .type)
            try c.encode(requestId, forKey: .requestId)
            try c.encode(behavior, forKey: .behavior)
        }
    }
}

/// Claude Code の許可依頼の request_id（l を除く a-z の小文字 5 文字）。
public enum PermissionRequestID {
    public static func isValid(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        return bytes.count == 5 && bytes.allSatisfy { $0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "z") && $0 != UInt8(ascii: "l") }
    }
}
