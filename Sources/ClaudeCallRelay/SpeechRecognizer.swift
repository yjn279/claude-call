@preconcurrency import AVFAudio
import ClaudeCallKit
import CoreMedia
import Foundation
import Speech

public enum RecognizerError: Error, CustomStringConvertible {
    case modelNotInstalled(String)
    case noAudioFormat

    public var description: String {
        switch self {
        case let .modelNotInstalled(id): "音声認識のモデル（\(id)）が入っていない。システム設定の音声入力で追加する"
        case .noAudioFormat: "音声認識の入力形式を決められない"
        }
    }
}

/// 発話の検出結果。
public enum UtteranceEvent: Equatable, Sendable {
    /// ひと続きの発話の最初の空でない認識結果。
    case speechStarted
    /// 無音で区切られた 1 件分の発話。
    case utterance(String)
}

/// 通話音声（16 kHz・モノラル・Int16）を受け取り、`SpeechTranscriber`（暫定結果あり）で認識して、
/// 話し始めと区切られた発話を `events` に流す。入力を終えなくても、無音が続けば発話が出る。
public actor SpeechRecognizer {
    public static let locale = Locale(identifier: "ja_JP")

    public nonisolated let events: AsyncStream<UtteranceEvent>
    private let eventContinuation: AsyncStream<UtteranceEvent>.Continuation
    private let now: @Sendable () -> Date
    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let format: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private var segmenter: UtteranceSegmenter
    private var tasks: [Task<Void, Never>] = []

    private var finals: [(end: Double, text: String)] = []
    private var volatile: (end: Double, text: String)?
    private var consumedUntil = 0.0
    private var fedSeconds = 0.0
    private var probedChange: Date?
    /// 声の大きさの音声が最後に終わった時刻（送った音声の先頭からの秒数）。
    private var voiceEnd = 0.0

    /// 声とみなす音量（Int16 の二乗平均平方根）。
    static let voiceLevel = 300.0

    /// ja_JP のモデルが入っていなければ例外を投げる。
    public static func verifyModel() async throws {
        let installed = await SpeechTranscriber.installedLocales
        guard installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else {
            throw RecognizerError.modelNotInstalled(locale.identifier)
        }
    }

    public init(silence: TimeInterval = 1.0, now: @escaping @Sendable () -> Date = { Date() }) async throws {
        try await Self.verifyModel()
        self.now = now
        segmenter = UtteranceSegmenter(silence: silence)
        (events, eventContinuation) = AsyncStream<UtteranceEvent>.makeStream()

        transcriber = SpeechTranscriber(locale: Self.locale, transcriptionOptions: [],
                                        reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let best = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw RecognizerError.noAudioFormat
        }
        format = best
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        input = continuation
        try await analyzer.start(inputSequence: stream)
        tasks = [
            Task { [transcriber] in
                do {
                    for try await result in transcriber.results {
                        self.receive(result)
                    }
                } catch {
                    Self.report(error)
                }
            },
            Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                    await self.poll()
                }
            },
        ]
    }

    /// 通話音声のバイト列を認識器へ送る。
    public func append(_ data: Data) throws {
        let wire = try PCM.buffer(from: data)
        let buffer = try PCM.buffer(from: data, format: format)
        input.yield(AnalyzerInput(buffer: buffer))
        fedSeconds += Double(wire.frameLength) / PCM.sampleRate
        if Self.rms(data) >= Self.voiceLevel { voiceEnd = fedSeconds }
    }

    /// 通話の終了。認識途中の発話を確定させて返し、認識器を止める。
    public func finish() async throws -> String? {
        input.finish()
        if fedSeconds == 0 {
            // 音声を一度も受けていない解析器は、入力の終わりも結果の終わりも待ち続けて戻らない。
            // 確定する発話も無いので、待たずに打ち切る。
            await analyzer.cancelAndFinishNow()
            tasks[0].cancel()
        } else {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            await tasks[0].value
        }
        tasks[1].cancel()
        let text = currentText()
        _ = segmenter.update(text: text, at: now())
        let rest = segmenter.finish()
        eventContinuation.finish()
        return rest
    }

    private func receive(_ result: SpeechTranscriber.Result) {
        // 認識器は無音から言葉を作る（「あ」「はい。」など）ことがあるので、声のない区間だけの結果は捨てる。
        guard result.range.start.seconds < voiceEnd else { return }
        let end = result.range.end.seconds
        guard end > consumedUntil else { return }
        let text = String(result.text.characters)
        if result.isFinal {
            finals.append((end, text))
            volatile = nil
        } else {
            volatile = (end, text)
        }
        if segmenter.update(text: currentText(), at: now()) {
            eventContinuation.yield(.speechStarted)
        }
    }

    private func poll() async {
        // 結果の変化が止まり、かつ声も止んでいるときだけ確定へ進む。話の途中で認識結果の到着が遅れただけでは確定しない。
        guard segmenter.isSilent(at: now()), fedSeconds - voiceEnd >= segmenter.silence else { return }
        // 認識器は結果を約 1 秒ごとにまとめて返す。結果の変化が止まっただけでは、話が終わったのか
        // 結果の到着待ちなのか区別できない。そこで、送った音声すべての認識を出させてから、なお変化がなければ確定する。
        if probedChange != segmenter.lastChange {
            probedChange = segmenter.lastChange
            await finalizeFedAudio()
            return
        }
        guard let utterance = segmenter.poll(at: now()) else { return }
        consumedUntil = fedSeconds
        finals.removeAll()
        volatile = nil
        eventContinuation.yield(.utterance(utterance))
        await finalizeFedAudio()
    }

    private func finalizeFedAudio() async {
        do {
            try await analyzer.finalize(through: CMTime(seconds: fedSeconds, preferredTimescale: 16_000))
        } catch {
            Self.report(error)
        }
    }

    private static func report(_ error: Error) {
        FileHandle.standardError.write(Data("音声認識の失敗: \(error)\n".utf8))
        EventLog.write("音声認識の失敗: \(error)")
    }

    private static func rms(_ data: Data) -> Double {
        let count = data.count / 2
        guard count > 0 else { return 0 }
        var sum = 0.0
        for i in 0..<count {
            let sample = Double(Int16(bitPattern: UInt16(data[data.startIndex + 2 * i]) | UInt16(data[data.startIndex + 2 * i + 1]) << 8))
            sum += sample * sample
        }
        return (sum / Double(count)).squareRoot()
    }

    private func currentText() -> String {
        (finals.map(\.text) + (volatile.map { [$0.text] } ?? [])).joined()
    }
}
