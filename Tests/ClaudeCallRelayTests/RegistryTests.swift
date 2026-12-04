import ClaudeCallKit
import Foundation
import Testing

@testable import ClaudeCallRelay

@Suite("RegistryTests")
struct RegistryTests {
    func connection() -> LocalConnection {
        var fds: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        close(fds[1])
        return LocalConnection(fd: fds[0])
    }

    @Test func projectNameIsDirectoryNameWithNumberForDuplicates() {
        let registry = SessionRegistry()
        _ = registry.register(pid: 10, projectDirectory: "/work/app", connection: connection())
        _ = registry.register(pid: 11, projectDirectory: "/other/app", connection: connection())
        _ = registry.register(pid: 12, projectDirectory: "/third/app", connection: connection())
        #expect(registry.sessionInfos().map(\.project) == ["app", "app 2", "app 3"])
    }

    @Test func samePIDReplacesOldRegistration() {
        let registry = SessionRegistry()
        let first = connection()
        let firstID = registry.register(pid: 10, projectDirectory: "/work/app", connection: first)
        let second = connection()
        let secondID = registry.register(pid: 10, projectDirectory: "/work/app", connection: second)
        let infos = registry.sessionInfos()
        #expect(infos.count == 1)
        #expect(infos.first?.id == secondID)
        #expect(infos.first?.project == "app")
        #expect(firstID != secondID)
        // 古い接続の切断は新しい登録を消さない。
        registry.unregister(connection: first)
        #expect(registry.sessionInfos().count == 1)
        registry.unregister(connection: second)
        #expect(registry.sessionInfos().isEmpty)
    }

    @Test func sessionsReflectBusyAndPending() throws {
        let paths = try makeTemporaryPaths()
        let registry = SessionRegistry()
        let server = LocalServer(paths: paths, registry: registry)
        try server.start()
        defer { server.stop() }

        let channel = try FakeChannel(socketPath: paths.socket.path)
        defer { channel.close() }
        #expect(try channel.register(pid: 4242, directory: "/work/app").type == .ok)
        #expect(registry.sessionInfos() == [SessionInfo(id: registry.sessionInfos()[0].id, project: "app", busy: false, pending: 0)])

        var request = LocalMessage(.permissionRequest)
        request.requestId = "abcde"
        request.toolName = "Bash"
        #expect(try channel.request(request).type == .ok)
        #expect(registry.sessionInfos()[0].pending == 1)

        request.requestId = "abclx"  // l は使わない
        #expect(try channel.request(request).type == .error)
        #expect(registry.sessionInfos()[0].pending == 1)
    }

    @Test func disconnectRemovesSession() throws {
        let paths = try makeTemporaryPaths()
        let registry = SessionRegistry()
        let server = LocalServer(paths: paths, registry: registry)
        try server.start()
        defer { server.stop() }

        let channel = try FakeChannel(socketPath: paths.socket.path)
        _ = try channel.register(pid: 4242, directory: "/work/app")
        #expect(registry.sessionInfos().count == 1)
        channel.close()
        #expect(eventually { registry.sessionInfos().isEmpty })
    }

    @Test func registerTwiceOnOneConnectionIsRejected() throws {
        let paths = try makeTemporaryPaths()
        let registry = SessionRegistry()
        let server = LocalServer(paths: paths, registry: registry)
        try server.start()
        defer { server.stop() }

        let channel = try FakeChannel(socketPath: paths.socket.path)
        defer { channel.close() }
        #expect(try channel.register(pid: 1, directory: "/a").type == .ok)
        #expect(try channel.register(pid: 2, directory: "/b").type == .error)
        #expect(registry.sessionInfos().count == 1)
    }

    @Test func socketIsOwnerOnlyAndRefusesSecondRelay() throws {
        let paths = try makeTemporaryPaths()
        let server = LocalServer(paths: paths, registry: SessionRegistry())
        try server.start()
        defer { server.stop() }
        var info = stat()
        #expect(stat(paths.socket.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        #expect(throws: ConfigError.self) { try LocalServer(paths: paths, registry: SessionRegistry()).start() }
    }

    @Test func matchesNearestRegisteredAncestor() {
        let registry = SessionRegistry()
        let outer = registry.register(pid: 100, projectDirectory: "/outer", connection: connection())
        let inner = registry.register(pid: 200, projectDirectory: "/inner", connection: connection())
        #expect(registry.session(matchingAncestors: [300, 200, 100])?.id == inner)
        #expect(registry.session(matchingAncestors: [300, 100])?.id == outer)
        #expect(registry.session(matchingAncestors: [300, 301]) == nil)
    }
}
