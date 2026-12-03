import CoreGraphics
import Foundation
import IOKit.pwr_mgt

/// この Mac の実際の操作状況。
struct SystemActivity: MacActivity {
    func idleSeconds() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    func isScreenLocked() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}

/// 有効にしている間、Mac のアイドルスリープを防ぐ（ディスプレイのスリープと画面ロックは妨げない）。
final class SleepGuard: @unchecked Sendable {
    private let name: String
    private var assertion: IOPMAssertionID = 0
    private var held = false
    private let lock = NSLock()

    init(name: String = "claude-call: sessions registered") { self.name = name }

    func setActive(_ active: Bool) {
        lock.withLock {
            guard active != held else { return }
            if active {
                let result = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn), name as CFString, &assertion)
                guard result == kIOReturnSuccess else {
                    FileHandle.standardError.write(Data("sleep: スリープを防げません（\(result)）\n".utf8))
                    return
                }
            } else {
                IOPMAssertionRelease(assertion)
            }
            held = active
        }
    }
}
