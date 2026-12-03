import CryptoKit
import Foundation

/// 中継の部品一式（登録表・内部向けの口・通話・外部向けの口）。
final class RelayRuntime: @unchecked Sendable {
    let registry = SessionRegistry()
    let switchboard: Switchboard
    let local: LocalServer
    let gateway: Gateway
    private let sleepGuard: SleepGuard
    /// 外部向けの待ち受け番号。
    let port: UInt16

    /// 内部向けと外部向けの口を起動する。
    init(config: Config, paths: ConfigPaths, synthesizer: CallSynthesizer, activity: MacActivity, ringer: Ringer,
         sleepGuard: SleepGuard = SleepGuard(), pollInterval: TimeInterval = 5,
         now: @escaping @Sendable () -> Date = { Date() }, toneInterval: TimeInterval = WaitTone.interval,
         makeRecognizer: @escaping @Sendable () async throws -> CallRecognizer) throws
    {
        let registry = registry
        let switchboard = Switchboard(registry: registry, activity: activity, ringer: ringer,
                                      idleSeconds: config.idleSeconds, now: now)
        self.switchboard = switchboard
        self.sleepGuard = sleepGuard
        let hub = CallHub(registry: registry, switchboard: switchboard, synthesizer: synthesizer,
                          toneInterval: toneInterval, makeRecognizer: makeRecognizer)
        local = LocalServer(
            paths: paths, registry: registry,
            onEvent: { event in
                sleepGuard.setActive(!registry.sessionInfos().isEmpty)
                hub.handle(event)
            },
            shouldDenyQuestion: { switchboard.shouldDenyQuestion(session: $0) })
        try local.start()
        gateway = Gateway(config: config, paths: paths, sessions: { registry.sessionInfos() },
                          onCall: { sessionID, peer in hub.startCall(sessionID: sessionID, peer: peer) })
        do {
            port = try gateway.start()
        } catch {
            local.stop()
            throw error
        }
        switchboard.start(interval: pollInterval)
    }

    func stop() {
        switchboard.stop()
        gateway.stop()
        local.stop()
        sleepGuard.setActive(false)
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
            let key = try P256.Signing.PrivateKey(pemRepresentation: String(contentsOf: paths.authKey, encoding: .utf8))
            let apns = APNsClient(config: config, paths: paths, key: key, transport: URLSessionTransport())
            runtime = try RelayRuntime(config: config, paths: paths, synthesizer: try SpeechSynthesizer(),
                                       activity: SystemActivity(), ringer: apns,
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
