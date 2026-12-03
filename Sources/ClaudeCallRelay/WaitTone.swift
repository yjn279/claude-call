import Foundation

/// 「つながっていて作業中」を伝える待機音。短く小さな音。
public enum WaitTone {
    /// 鳴らす間隔（秒）。
    public static let interval: TimeInterval = 3

    /// 通話音声の形式（16 kHz・モノラル・Int16 リトルエンディアン）の PCM。
    public static let pcm: Data = {
        let rate = 16_000.0
        let frames = Int(rate * 0.15)
        var data = Data(capacity: frames * 2)
        for i in 0..<frames {
            let t = Double(i) / rate
            let envelope = sin(Double.pi * Double(i) / Double(frames))
            let sample = Int16(sin(2 * Double.pi * 660 * t) * envelope * 0.08 * Double(Int16.max))
            let v = UInt16(bitPattern: sample).littleEndian
            data.append(UInt8(truncatingIfNeeded: v))
            data.append(UInt8(truncatingIfNeeded: v >> 8))
        }
        return data
    }()
}
