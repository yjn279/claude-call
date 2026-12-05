import ClaudeCallKit
import Foundation
import PushKit

/// VoIP プッシュの登録と受信。受信したら、ハンドラから戻る前に着信を報告する。
@MainActor
final class PushRegistrar: NSObject, ObservableObject, PKPushRegistryDelegate {
    @Published private(set) var registrationStatus = "未登録"

    private let api: RelayAPI
    private let calls: CallController
    private var registry: PKPushRegistry?

    init(api: RelayAPI, calls: CallController) {
        self.api = api
        self.calls = calls
        super.init()
    }

    func start() {
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        Log.push.notice("PushKit の登録を始めました")
        self.registry = registry
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        let token = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        Log.push.notice("PushKit のトークンを取得しました（\(token.count) 文字）")
        Task { @MainActor in
            do {
                try await api.registerDevice(token: token)
                Log.push.notice("端末の登録に成功しました")
                registrationStatus = "登録済み"
            } catch {
                Log.push.error("端末の登録に失敗しました: \(String(describing: error), privacy: .public)")
                registrationStatus = "未登録（\(error)）"
            }
        }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        Log.push.notice("PushKit のトークンが無効になりました")
        Task { @MainActor in registrationStatus = "未登録" }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                                  for type: PKPushType, completion: @escaping () -> Void) {
        Log.push.notice("VoIP プッシュを受信しました")
        MainActor.assumeIsolated {
            calls.reportIncoming(dictionary: payload.dictionaryPayload)
        }
        completion()
    }
}
