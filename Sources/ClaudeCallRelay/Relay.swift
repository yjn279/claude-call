import Foundation

/// 中継の部品一式（登録表・内部向けの口・通話・外部向けの口）。
final class RelayRuntime: @unchecked Sendable {
    let registry = SessionRegistry()
    let local: LocalServer
    let gateway: Gateway
    /// 外部向けの待ち受け番号。
    let port: UInt16

    /// 内部向けと外部向けの口を起動する。
    init(config: Config, paths: ConfigPaths, synthesizer: CallSynthesizer, toneInterval: TimeInterval = WaitTone.interval,
         makeRecognizer: @escaping @Sendable () async throws -> CallRecognizer) throws
    {
        let registry = registry
        let hub = CallHub(registry: registry, synthesizer: synthesizer, toneInterval: toneInterval,
                          makeRecognizer: makeRecognizer)
        local = LocalServer(paths: paths, registry: registry, onEvent: { hub.handle($0) })
        try local.start()
        gateway = Gateway(config: config, paths: paths, sessions: { registry.sessionInfos() },
                          onCall: { sessionID, peer in hub.startCall(sessionID: sessionID, peer: peer) })
        do {
            port = try gateway.start()
        } catch {
            local.stop()
            throw error
        }
    }

    func stop() {
        gateway.stop()
        local.stop()
    }
}

/// `claude-call relay`: 設定を検査して外部向けの口を起動し、止められるまで動き続ける。
public enum Relay {
    /// 起動に失敗したら理由を表示して 1 を返す。成功したときは戻らない。
    public static func run(arguments: [String]) -> Int32 {
        guard arguments.isEmpty else {
            FileHandle.standardError.write(Data("relay: 引数は取りません\n".utf8))
            return 1
        }
        let runtime: RelayRuntime
        do {
            let paths = try ConfigPaths.fromEnvironment()
            let config = try Config.load(paths: paths)
            try blocking { try await SpeechRecognizer.verifyModel() }
            runtime = try RelayRuntime(config: config, paths: paths, synthesizer: try SpeechSynthesizer(),
                                       makeRecognizer: { try await SpeechRecognizer() })
            FileHandle.standardError.write(Data("relay: 127.0.0.1:\(runtime.port) で待ち受けています\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("relay: \(error)\n".utf8))
            return 1
        }
        let signals = [SIGTERM, SIGINT].map { number -> DispatchSourceSignal in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                runtime.stop()
                exit(0)
            }
            source.resume()
            return source
        }
        withExtendedLifetime(signals) { dispatchMain() }
    }
}

/// 同期の文脈から非同期の処理を待つ（起動時の検査用）。
private func blocking(_ work: @escaping @Sendable () async throws -> Void) throws {
    let done = DispatchSemaphore(value: 0)
    let failure = Locked<Error?>(nil)
    Task {
        do { try await work() } catch { failure.set(error) }
        done.signal()
    }
    done.wait()
    if let error = failure.get() { throw error }
}
