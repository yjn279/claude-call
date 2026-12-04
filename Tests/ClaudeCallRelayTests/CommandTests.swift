import Testing
@testable import ClaudeCallRelay

@Suite struct CommandTests {
    @Test func helpListsAllSubcommands() {
        for name in ["setup", "relay", "channel", "hook"] {
            #expect(Command.help.contains(name))
        }
    }

    @Test func unimplementedAndUnknownExitWithOne() {
        #expect(Command.run(arguments: ["setup"]) == 1)
        #expect(Command.run(arguments: ["nope"]) == 1)
        #expect(Command.run(arguments: []) == 1)
        #expect(Command.run(arguments: ["--help"]) == 0)
    }
}
