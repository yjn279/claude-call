@preconcurrency import AVFAudio
import ClaudeCallKit
import os

/// 通話中の音声。マイク（エコー除去つき）を 16 kHz の PCM にして送り、受けた PCM を順に再生する。
@MainActor
final class CallAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let muted = OSAllocatedUnfairLock(initialState: false)
    private let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: PCM.sampleRate, channels: PCM.channelCount)!
    private var isRunning = false

    var isMuted: Bool {
        get { muted.withLock { $0 } }
        set { muted.withLock { $0 = newValue } }
    }

    /// CallKit が音声セッションを有効にしたあとに呼ぶ。`send` はオーディオのスレッドから呼ばれる。
    func start(send: @escaping @Sendable (Data) -> Void) throws {
        guard !isRunning else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat)

        let input = engine.inputNode
        try input.setVoiceProcessingEnabled(true)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)

        let muted = muted
        input.installTap(onBus: 0, bufferSize: 4096, format: input.outputFormat(forBus: 0)) { buffer, _ in
            guard !muted.withLock({ $0 }), let data = try? PCM.data(from: buffer), !data.isEmpty else { return }
            send(data)
        }
        engine.prepare()
        try engine.start()
        player.play()
        isRunning = true
        Log.audio.notice("音声エンジンを開始しました")
    }

    func play(_ data: Data) throws {
        guard isRunning else { return }
        player.scheduleBuffer(try PCM.buffer(from: data, format: playbackFormat))
    }

    /// 再生待ちを捨てて止める。
    func flush() {
        guard isRunning else { return }
        player.stop()
        player.play()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        engine.detach(player)
        Log.audio.notice("音声エンジンを停止しました")
    }
}
