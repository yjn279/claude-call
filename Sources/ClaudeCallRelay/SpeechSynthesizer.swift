@preconcurrency import AVFAudio
import ClaudeCallKit
import Foundation

public enum SynthesisError: Error, CustomStringConvertible {
    case noVoice
    case noAudio

    public var description: String {
        switch self {
        case .noVoice: "ja-JP の音声が見つからない"
        case .noAudio: "音声合成が音声を出さなかった"
        }
    }
}

/// ja-JP の声で読み上げた音声を、通話音声の形式の PCM にする。
public final class SpeechSynthesizer: @unchecked Sendable {
    private let voice: AVSpeechSynthesisVoice
    private let lock = NSLock()
    private var active: [AVSpeechSynthesizer] = []

    public init() throws {
        guard let voice = AVSpeechSynthesisVoice(language: "ja-JP") else { throw SynthesisError.noVoice }
        self.voice = voice
    }

    public func synthesize(_ text: String) async throws -> Data {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        let synthesizer = AVSpeechSynthesizer()
        lock.withLock { active.append(synthesizer) }
        defer { lock.withLock { active.removeAll { $0 === synthesizer } } }

        let buffers: [AVAudioPCMBuffer] = await withCheckedContinuation { continuation in
            let collected = Collected()
            synthesizer.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    if let all = collected.finish() { continuation.resume(returning: all) }
                } else {
                    collected.add(pcm)
                }
            }
        }
        guard let first = buffers.first else { throw SynthesisError.noAudio }
        let total = buffers.reduce(0) { $0 + Int($1.frameLength) }
        guard let joined = AVAudioPCMBuffer(pcmFormat: first.format, frameCapacity: AVAudioFrameCount(total)),
              let target = joined.floatChannelData?[0] else { throw SynthesisError.noAudio }
        var offset = 0
        for buffer in buffers {
            guard let source = buffer.floatChannelData?[0] else { throw SynthesisError.noAudio }
            (target + offset).update(from: source, count: Int(buffer.frameLength))
            offset += Int(buffer.frameLength)
        }
        joined.frameLength = AVAudioFrameCount(total)
        return try PCM.data(from: joined)
    }

    private final class Collected: @unchecked Sendable {
        private var buffers: [AVAudioPCMBuffer] = []
        private var done = false
        func add(_ b: AVAudioPCMBuffer) { if !done { buffers.append(b) } }
        func finish() -> [AVAudioPCMBuffer]? {
            guard !done else { return nil }
            done = true
            return buffers
        }
    }
}
