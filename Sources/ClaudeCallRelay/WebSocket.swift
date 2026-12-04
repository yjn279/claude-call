import CryptoKit
import Foundation

enum WebSocketError: Error, Equatable {
    case protocolViolation(String)
    case messageTooLarge

    var closeCode: UInt16 {
        switch self {
        case .protocolViolation: 1002
        case .messageTooLarge: 1009
        }
    }
}

enum WebSocketMessage: Equatable {
    case text(String)
    case binary(Data)
    case ping(Data)
    case pong
    case close
}

enum WebSocketFrame {
    static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    static func acceptKey(for key: String) -> String {
        Data(Insecure.SHA1.hash(data: Data((key + guid).utf8))).base64EncodedString()
    }

    /// サーバーからの（マスクしない）フレーム。
    static func encode(opcode: UInt8, payload: Data) -> Data {
        var frame = Data([0x80 | opcode])
        switch payload.count {
        case ..<126:
            frame.append(UInt8(payload.count))
        case ..<65536:
            frame.append(126)
            frame.append(contentsOf: [UInt8(payload.count >> 8), UInt8(payload.count & 0xff)])
        default:
            frame.append(127)
            for shift in stride(from: 56, through: 0, by: -8) { frame.append(UInt8((payload.count >> shift) & 0xff)) }
        }
        return frame + payload
    }

    static func closePayload(code: UInt16, reason: String) -> Data {
        Data([UInt8(code >> 8), UInt8(code & 0xff)]) + Data(reason.utf8.prefix(100))
    }
}

/// クライアントからのフレームを読む。マスクの無いフレームは拒否する。
struct WebSocketParser {
    private var buffer = Data()
    private var fragmentOpcode: UInt8?
    private var fragments = Data()
    private let maxMessageBytes: Int

    init(maxMessageBytes: Int) { self.maxMessageBytes = maxMessageBytes }

    mutating func feed(_ data: Data) throws -> [WebSocketMessage] {
        buffer.append(data)
        var messages: [WebSocketMessage] = []
        while let message = try nextFrame() {
            if let message { messages.append(message) }
            if message == .close { break }
        }
        return messages
    }

    /// 完全なフレームが無ければ nil。フレームはあるが完成した 1 件が無いときは .some(nil)。
    private mutating func nextFrame() throws -> WebSocketMessage?? {
        guard buffer.count >= 2 else { return nil }
        let b = Array(buffer.prefix(14))
        let fin = b[0] & 0x80 != 0
        let opcode = b[0] & 0x0f
        guard b[0] & 0x70 == 0 else { throw WebSocketError.protocolViolation("予約ビットが立っています") }
        guard b[1] & 0x80 != 0 else { throw WebSocketError.protocolViolation("マスクがありません") }
        var length = Int(b[1] & 0x7f)
        var offset = 2
        if length == 126 {
            guard b.count >= 4 else { return nil }
            length = Int(b[2]) << 8 | Int(b[3])
            offset = 4
        } else if length == 127 {
            guard b.count >= 10 else { return nil }
            guard b[2] == 0, b[3] == 0, b[4] == 0, b[5] == 0, b[6] & 0x80 == 0 else {
                throw WebSocketError.messageTooLarge
            }
            length = (2...9).reduce(0) { $0 << 8 | Int(b[$1]) }
            offset = 10
        }
        let isControl = opcode & 0x08 != 0
        if isControl, !fin || length > 125 { throw WebSocketError.protocolViolation("制御フレームが不正です") }
        if length > maxMessageBytes { throw WebSocketError.messageTooLarge }
        guard buffer.count >= offset + 4 + length else { return nil }
        let mask = Array(buffer.dropFirst(offset).prefix(4))
        var payload = Data(buffer.dropFirst(offset + 4).prefix(length))
        for i in payload.indices { payload[i] ^= mask[(i - payload.startIndex) % 4] }
        buffer = Data(buffer.dropFirst(offset + 4 + length))

        switch opcode {
        case 0x8: return .some(.close)
        case 0x9: return .some(.ping(payload))
        case 0xA: return .some(.pong)
        case 0x0, 0x1, 0x2:
            if opcode == 0 {
                guard fragmentOpcode != nil else { throw WebSocketError.protocolViolation("継続の相手がありません") }
            } else {
                guard fragmentOpcode == nil else { throw WebSocketError.protocolViolation("断片化の途中です") }
                fragmentOpcode = opcode
            }
            fragments.append(payload)
            if fragments.count > maxMessageBytes { throw WebSocketError.messageTooLarge }
            guard fin else { return .some(nil) }
            let kind = fragmentOpcode!
            let whole = fragments
            fragmentOpcode = nil
            fragments = Data()
            if kind == 0x2 { return .some(.binary(whole)) }
            guard let text = String(data: whole, encoding: .utf8) else {
                throw WebSocketError.protocolViolation("テキストが UTF-8 ではありません")
            }
            return .some(.text(text))
        default:
            throw WebSocketError.protocolViolation("未知の opcode です")
        }
    }
}
