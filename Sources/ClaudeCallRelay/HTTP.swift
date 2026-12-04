import Foundation

/// 解釈済みの HTTP/1.1 要求。ヘッダー名は小文字にそろえる。
struct HTTPRequest: Equatable {
    var method: String
    var path: String
    var query: [String: String]
    var headers: [String: String]
    var body: Data
}

/// 要求の解釈の失敗。`status` は返す応答の状態コード。
enum HTTPParseError: Error, Equatable {
    case headerTooLarge
    case bodyTooLarge
    case malformed(String)

    var status: Int {
        switch self {
        case .headerTooLarge: 431
        case .bodyTooLarge: 413
        case .malformed: 400
        }
    }
}

/// 1 件の要求を段階的に読む最小の HTTP/1.1 パーサー。Transfer-Encoding は扱わない。
struct HTTPRequestParser {
    static let maxHeaderBytes = 16 * 1024
    static let maxBodyBytes = 64 * 1024

    private var buffer = Data()
    private var head: (method: String, path: String, query: [String: String], headers: [String: String])?
    private var bodyLength = 0

    /// データを足す。要求がそろったら、要求と余りのバイト列を返す。
    mutating func feed(_ data: Data) throws -> (request: HTTPRequest, rest: Data)? {
        buffer.append(data)
        if head == nil {
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if buffer.count > Self.maxHeaderBytes { throw HTTPParseError.headerTooLarge }
                return nil
            }
            if end.upperBound > Self.maxHeaderBytes { throw HTTPParseError.headerTooLarge }
            let text = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
            head = try Self.parseHead(text)
            bodyLength = try Self.contentLength(head!.headers)
            buffer = Data(buffer[end.upperBound...])
        }
        guard let head, buffer.count >= bodyLength else { return nil }
        let body = Data(buffer.prefix(bodyLength))
        let rest = Data(buffer.dropFirst(bodyLength))
        return (HTTPRequest(method: head.method, path: head.path, query: head.query,
                            headers: head.headers, body: body), rest)
    }

    private static func parseHead(_ text: String) throws
        -> (method: String, path: String, query: [String: String], headers: [String: String])
    {
        var lines = text.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1."), requestLine[1].hasPrefix("/"),
            let components = URLComponents(string: String(requestLine[1]))
        else {
            throw HTTPParseError.malformed("要求行が不正です")
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else {
                throw HTTPParseError.malformed("ヘッダーが不正です")
            }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if headers[name] != nil, name == "content-length" || name == "authorization" {
                throw HTTPParseError.malformed("\(name) が重複しています")
            }
            headers[name] = value
        }
        return (String(requestLine[0]), components.path, query, headers)
    }

    private static func contentLength(_ headers: [String: String]) throws -> Int {
        if headers["transfer-encoding"] != nil { throw HTTPParseError.malformed("Transfer-Encoding は扱えません") }
        guard let value = headers["content-length"] else { return 0 }
        guard let length = Int(value), length >= 0, value.allSatisfy(\.isASCII) else {
            throw HTTPParseError.malformed("Content-Length が不正です")
        }
        if length > maxBodyBytes { throw HTTPParseError.bodyTooLarge }
        return length
    }
}

/// 応答の組み立て。接続は応答のたびに閉じる。
enum HTTPResponse {
    static func make(status: Int, reason: String, headers: [(String, String)] = [], body: Data = Data(),
                     closing: Bool = true) -> Data {
        var text = "HTTP/1.1 \(status) \(reason)\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        if closing { text += "Content-Length: \(body.count)\r\nConnection: close\r\n" }
        text += "\r\n"
        return Data(text.utf8) + body
    }

    static func text(_ status: Int, _ reason: String) -> Data {
        make(status: status, reason: reason, headers: [("Content-Type", "text/plain; charset=utf-8")],
             body: Data(reason.utf8))
    }

    static func json(_ body: Data) -> Data {
        make(status: 200, reason: "OK", headers: [("Content-Type", "application/json")], body: body)
    }

    static func reason(for status: Int) -> String {
        switch status {
        case 400: "Bad Request"
        case 413: "Payload Too Large"
        case 431: "Request Header Fields Too Large"
        default: "Error"
        }
    }
}
