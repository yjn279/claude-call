import ClaudeCallKit
import SwiftUI

struct RootView: View {
    let model: AppModel
    @ObservedObject private var calls: CallController

    init(model: AppModel) {
        self.model = model
        calls = model.calls
    }

    var body: some View {
        if calls.isInCall {
            CallView(calls: calls)
        } else {
            SessionListView(api: model.api, calls: calls, push: model.push)
        }
    }
}

struct SessionListView: View {
    let api: RelayAPI
    @ObservedObject var calls: CallController
    @ObservedObject var push: PushRegistrar
    @State private var sessions: [SessionInfo] = []
    @State private var loadError: String?

    var body: some View {
        List {
            Text("着信: \(push.registrationStatus)").font(.footnote)
            if let message = calls.errorMessage ?? loadError {
                Text(message).font(.footnote).foregroundStyle(.red)
            }
            ForEach(sessions, id: \.id) { session in
                Button { calls.startCall(session: session) } label: {
                    VStack(alignment: .leading) {
                        Text(session.project)
                        Text(status(of: session)).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            Button("更新") { Task { await load() } }
        }
        .task { await load() }
    }

    private func status(of session: SessionInfo) -> String {
        var parts = [session.busy ? "作業中" : "待機中"]
        if session.pending > 0 { parts.append("保留 \(session.pending) 件") }
        return parts.joined(separator: " ・ ")
    }

    private func load() async {
        do {
            sessions = try await api.sessions()
            loadError = nil
        } catch {
            sessions = []
            loadError = "一覧を取得できません: \(error)"
        }
    }
}

struct CallView: View {
    @ObservedObject var calls: CallController

    var body: some View {
        VStack {
            Text(calls.project ?? "").font(.headline)
            if let startedAt = calls.startedAt {
                Text(startedAt, style: .timer).font(.footnote).monospacedDigit()
            } else {
                Text("呼び出し中").font(.footnote)
            }
            if let message = calls.errorMessage {
                Text(message).font(.footnote).foregroundStyle(.red)
            }
            if let prompt = calls.permission {
                VStack {
                    Text("許可: \(prompt.toolName)").font(.footnote)
                    Text(prompt.description).font(.footnote).lineLimit(3)
                    HStack {
                        Button("拒否") { calls.decide(.deny) }.tint(.red)
                        Button("許可") { calls.decide(.allow) }.tint(.green)
                    }
                }
            } else {
                ScrollView {
                    ForEach(calls.captions) { line in
                        Text(line.text)
                            .font(.footnote)
                            .foregroundStyle(line.speaker == .user ? Color.blue : Color.primary)
                            .frame(maxWidth: .infinity, alignment: line.speaker == .user ? .trailing : .leading)
                    }
                }
            }
            HStack {
                Button(calls.isMuted ? "消音解除" : "消音") { calls.toggleMute() }
                Button("終了") { calls.endCall() }.tint(.red)
            }
        }
    }
}
