@preconcurrency import AVFAudio
import ClaudeCallKit
import os

enum CallAudioError: Error, CustomStringConvertible {
    case noInput

    var description: String {
        switch self {
        case .noInput: "マイクが使えません（入力の形式が 0 Hz です）"
        }
    }
}

/// 通話中の音声。マイク（エコー除去つき）を 16 kHz の PCM にして送り、受けた PCM を順に再生する。
@MainActor
final class CallAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let muted = OSAllocatedUnfairLock(initialState: false)
    private let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: PCM.sampleRate, channels: PCM.channelCount)!
    private var isRunning = false
    /// エンジンが動く前に届いた音声。動き出したら先に再生する。
    private var pending: [Data] = []

    var isMuted: Bool {
        get { muted.withLock { $0 } }
        set { muted.withLock { $0 = newValue } }
    }

    /// CallKit が音声セッションを有効にしたあとに呼ぶ。`send` はオーディオのスレッドから呼ばれる。
    /// マイクが使えないときも、再生のためにエンジンは動かし、そのうえで `CallAudioError.noInput` を投げる（送話はできない）。
    func start(send: @escaping @Sendable (Data) -> Void) throws {
        guard !isRunning else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat)

        let input = engine.inputNode
        let hasInput = input.outputFormat(forBus: 0).sampleRate > 0
        if hasInput {
            try input.setVoiceProcessingEnabled(true)
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)

        if hasInput {
            let muted = muted
            input.installTap(onBus: 0, bufferSize: 4096, format: input.outputFormat(forBus: 0)) { buffer, _ in
                guard !muted.withLock({ $0 }), let data = try? PCM.data(from: buffer), !data.isEmpty else { return }
                send(data)
            }
        }
        engine.prepare()
        try engine.start()
        player.play()
        isRunning = true
        Log.audio.notice("音声エンジンを開始しました")
        for data in pending { try play(data) }
        pending = []
        if !hasInput {
            Log.audio.error("マイクが使えません: 入力の形式が 0 Hz です")
            throw CallAudioError.noInput
        }
    }

    func play(_ data: Data) throws {
        guard isRunning else {
            pending.append(data)
            return
        }
        player.scheduleBuffer(try PCM.buffer(from: data, format: playbackFormat))
    }

    /// 再生待ちを捨てて止める。
    func flush() {
        pending = []
        guard isRunning else { return }
        player.stop()
        player.play()
    }

    func stop() {
        pending = []
        guard isRunning else { return }
        isRunning = false
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        engine.detach(player)
        Log.audio.notice("音声エンジンを停止しました")
    }
}
