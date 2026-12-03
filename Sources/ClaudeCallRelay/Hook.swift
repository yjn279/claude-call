import Foundation

/// `claude-call hook`: Claude Code のフックの入力（標準入力の JSON）を中継へ伝える。
/// 終了コードは成功が 0、失敗は 1（理由は標準エラー）。2 は決して返さない。
public enum Hook {
    struct Input: Decodable {
        let hook_event_name: String
        let last_assistant_message: String?
        let tool_name: String?
    }

    public static func run(arguments: [String], input: Data) -> Int32 {
        do {
            guard arguments.isEmpty else { throw ConfigError("引数は取りません") }
            let paths = try ConfigPaths.fromEnvironment()
            let reply = try send(input: input, ancestors: ProcessTree.ancestors(of: getpid()), socketPath: paths.socket.path)
            // 拒否のときだけ Claude Code へ判断を返す。許可のときは何も出さず、通常の確認に任せる。
            if reply.decision == "deny" {
                let output: [String: Any] = [
                    "hookSpecificOutput": [
                        "hookEventName": "PreToolUse",
                        "permissionDecision": "deny",
                        "permissionDecisionReason": reply.reason ?? "",
                    ]
                ]
                print(String(decoding: try JSONSerialization.data(withJSONObject: output), as: UTF8.self))
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("hook: \(error)\n".utf8))
            return 1
        }
    }

    @discardableResult
    static func send(input: Data, ancestors: [Int32], socketPath: String) throws -> LocalMessage {
        let parsed: Input
        do {
            parsed = try JSONDecoder().decode(Input.self, from: input)
        } catch {
            throw ConfigError("入力の JSON を読めません: \(error)")
        }
        guard ["Stop", "UserPromptSubmit", "PreToolUse"].contains(parsed.hook_event_name) else {
            throw ConfigError("扱わない出来事です: \(parsed.hook_event_name)")
        }
        var message = LocalMessage(.hook)
        message.ancestors = ancestors
        message.event = parsed.hook_event_name
        message.message = parsed.last_assistant_message
        message.toolName = parsed.tool_name

        let fd = try UnixSocket.connect(path: socketPath)
        defer { close(fd) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard UnixSocket.writeAll(fd, try message.line()) else { throw ConfigError("中継へ送れませんでした") }
        var buffer = Data()
        guard let line = UnixSocket.readLine(fd, buffer: &buffer, maxBytes: LocalConnection.maxLineBytes),
            let reply = try? JSONDecoder().decode(LocalMessage.self, from: line)
        else {
            throw ConfigError("中継から確認が返りません")
        }
        guard reply.type == .ok else { throw ConfigError(reply.reason ?? "中継が拒否しました") }
        return reply
    }
}

enum ProcessTree {
    /// 親 PID の並び（近い順。PID 1 は含めない）。
    static func ancestors(of pid: Int32) -> [Int32] {
        var result: [Int32] = []
        var current = pid
        while let parent = parent(of: current), parent > 1, !result.contains(parent) {
            result.append(parent)
            current = parent
        }
        return result
    }

    private static func parent(of pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }
}
