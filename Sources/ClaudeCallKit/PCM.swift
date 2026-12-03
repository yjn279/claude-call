@preconcurrency import AVFAudio
import Foundation

public enum PCMError: Error, Equatable {
    case conversionFailed(String)
}

/// 通話音声の形式と、PCM とオーディオバッファの相互変換。
/// 通話音声は 16,000 Hz・モノラル・16bit 符号付き整数・リトルエンディアン。
public enum PCM {
    public static let sampleRate: Double = 16_000
    public static let channelCount: AVAudioChannelCount = 1
    public static let bytesPerSample = 2

    /// 通話音声の形式（Int16・インターリーブなし・モノラル）。
    public static var wireFormat: AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate,
                      channels: channelCount, interleaved: false)!
    }

    /// 任意の形式のバッファを通話音声のバイト列にする。
    public static func data(from buffer: AVAudioPCMBuffer) throws -> Data {
        let converted = try convert(buffer, to: wireFormat)
        guard let samples = converted.int16ChannelData?[0] else {
            throw PCMError.conversionFailed("no int16 channel data")
        }
        var data = Data(count: Int(converted.frameLength) * bytesPerSample)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: UInt8.self)
            for i in 0..<Int(converted.frameLength) {
                let v = UInt16(bitPattern: samples[i]).littleEndian
                out[2 * i] = UInt8(truncatingIfNeeded: v)
                out[2 * i + 1] = UInt8(truncatingIfNeeded: v >> 8)
            }
        }
        return data
    }

    /// 通話音声のバイト列を、指定した形式（省略時は通話音声の形式）のバッファにする。
    public static func buffer(from data: Data, format: AVAudioFormat? = nil) throws -> AVAudioPCMBuffer {
        guard data.count % bytesPerSample == 0 else {
            throw PCMError.conversionFailed("odd byte count: \(data.count)")
        }
        let frames = AVAudioFrameCount(data.count / bytesPerSample)
        guard let source = AVAudioPCMBuffer(pcmFormat: wireFormat, frameCapacity: max(frames, 1)),
              let samples = source.int16ChannelData?[0] else {
            throw PCMError.conversionFailed("cannot allocate buffer")
        }
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<Int(frames) {
                let v = UInt16(bytes[2 * i]) | (UInt16(bytes[2 * i + 1]) << 8)
                samples[i] = Int16(bitPattern: UInt16(littleEndian: v))
            }
        }
        source.frameLength = frames
        guard let format else { return source }
        return try convert(source, to: format)
    }

    private static func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        if buffer.format == format { return buffer }
        guard let converter = AVAudioConverter(from: buffer.format, to: format) else {
            throw PCMError.conversionFailed("unsupported conversion \(buffer.format) -> \(format)")
        }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw PCMError.conversionFailed("cannot allocate output buffer")
        }
        nonisolated(unsafe) var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error {
            throw PCMError.conversionFailed(error?.localizedDescription ?? "unknown")
        }
        return output
    }
}
