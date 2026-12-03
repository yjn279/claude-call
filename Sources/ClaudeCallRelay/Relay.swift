import Foundation

/// `claude-call relay`: 設定を検査して外部向けの口を起動し、止められるまで動き続ける。
public enum Relay {
    /// 起動に失敗したら理由を表示して 1 を返す。成功したときは戻らない。
    public static func run(arguments: [String]) -> Int32 {
        guard arguments.isEmpty else {
            FileHandle.standardError.write(Data("relay: 引数は取りません\n".utf8))
            return 1
        }
        let gateway: Gateway
        let local: LocalServer
        do {
            let paths = try ConfigPaths.fromEnvironment()
            let config = try Config.load(paths: paths)
            let registry = SessionRegistry()
            local = LocalServer(paths: paths, registry: registry)
            try local.start()
            gateway = Gateway(config: config, paths: paths, sessions: { registry.sessionInfos() }, onCall: { _, peer in
                peer.close(code: 1011, reason: "通話は未対応です")
            })
            try gateway.start()
            FileHandle.standardError.write(Data("relay: 127.0.0.1:\(config.port) で待ち受けています\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("relay: \(error)\n".utf8))
            return 1
        }
        let signals = [SIGTERM, SIGINT].map { number -> DispatchSourceSignal in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                gateway.stop()
                local.stop()
                exit(0)
            }
            source.resume()
            return source
        }
        withExtendedLifetime(signals) { dispatchMain() }
    }
}
