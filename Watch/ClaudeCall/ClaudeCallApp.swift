import SwiftUI

@main
struct ClaudeCallApp: App {
    private let model = Result { try AppModel() }

    var body: some Scene {
        WindowGroup {
            switch model {
            case let .success(model):
                RootView(model: model)
            case let .failure(error):
                ScrollView { Text("設定エラー\n" + String(describing: error)).foregroundStyle(.red) }
            }
        }
    }
}

/// 設定が読めたときだけ作られる、アプリ全体の部品。
@MainActor
final class AppModel {
    let api: RelayAPI
    let calls: CallController
    let push: PushRegistrar

    init() throws {
        api = RelayAPI(config: try AppConfig.load())
        calls = CallController(api: api)
        push = PushRegistrar(api: api, calls: calls)
        push.start()
    }
}
