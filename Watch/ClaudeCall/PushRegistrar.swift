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
        self.registry = registry
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        let token = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in
            do {
                try await api.registerDevice(token: token)
                registrationStatus = "登録済み"
            } catch {
                registrationStatus = "未登録（\(error)）"
            }
        }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        Task { @MainActor in registrationStatus = "未登録" }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                                  for type: PKPushType, completion: @escaping () -> Void) {
        MainActor.assumeIsolated {
            calls.reportIncoming(dictionary: payload.dictionaryPayload)
        }
        completion()
    }
}
