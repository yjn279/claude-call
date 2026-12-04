import Foundation
import os

/// 出来事の記録。Mac の Console.app や `log` コマンドで、subsystem（バンドル ID）と category を指定して読む。
/// 秘密（Bearer トークン、端末トークンの値）は出さない。
enum Log {
    private static let subsystem = Bundle.main.bundleIdentifier!

    static let push = Logger(subsystem: subsystem, category: "push")
    static let call = Logger(subsystem: subsystem, category: "call")
    static let socket = Logger(subsystem: subsystem, category: "socket")
    static let audio = Logger(subsystem: subsystem, category: "audio")
}
