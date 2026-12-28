// API: TerminalAgentLaunchStore persists one repo's last launch across app runs.
// TerminalRestoreController receives selection changes and sends shell and agent
// requests to TerminalSessionDriving. Its exit callback acknowledges the restored
// agent quitting in the terminal, not the tab disappearing or the app shutting down.
// AC5 (README.md and real-repo-mode.md describe auto-restore and clearing on quit)
// is documentation-only; the reviewer checks it in the implementation diff.

import AgentOSAdapters
import Foundation
import Testing

@Suite @MainActor
struct GH_250Tests {
    nonisolated private static let sessionID = "b3618351-99b6-4e8b-ab25-5d744c424b9f"

    @Test(arguments: ResumeCase.allCases)
    fileprivate func firstTerminalSelectionResumesTheSavedAgentInTheRepository(scenario: ResumeCase) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.launchStore.save(scenario.savedLaunch)

        let terminal = RecordingTerminal()
        let restarted = fixture.controller(driving: terminal)
        try restarted.setTerminalSelected(false)
        #expect(terminal.commands.isEmpty, "Opening the repo on another tab must not resume the agent.")

        try restarted.setTerminalSelected(true)

        #expect(terminal.shellDirectories.map(\.standardizedFileURL.path) == [fixture.repository.path])
        let command = try #require(terminal.commands.first, "The first selection must submit a resume command.")
        #expect(command.directory.standardizedFileURL.path == fixture.repository.path)
        #expect(scenario.resumeCommands.contains(command.argv), "Resume the saved tool and, for Copilot, its exact session.")
        #expect(terminal.commands.count == 1)
    }

    @Test func repositoryWithoutASavedLaunchOpensOnlyItsShell() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // A different repository's saved session is not a fallback.
        try fixture.launchStore(for: "other-repo").save(.claude)
        let terminal = RecordingTerminal()
        let controller = fixture.controller(driving: terminal)

        try controller.setTerminalSelected(true)

        #expect(terminal.shellDirectories.map(\.standardizedFileURL.path) == [fixture.repository.path],
                "With no saved launch the user must still get the ordinary shell.")
        #expect(terminal.commands.isEmpty, "Leave the shell idle; don't run any agent command.")
    }

    @Test func switchingAwayAndBackDoesNotResumeTheAgentAgain() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.launchStore.save(.claude)
        let terminal = RecordingTerminal()
        let controller = fixture.controller(driving: terminal)

        try controller.setTerminalSelected(true)
        #expect(terminal.commands.count == 1, "The initial selection resumes the saved agent.")
        try controller.setTerminalSelected(false)
        try controller.setTerminalSelected(true)

        #expect(terminal.commands.map(\.argv) == [["claude", "--continue"]],
                "Returning to Terminal during the same run must not launch a second agent.")
    }

    @Test func quittingTheRestoredAgentLeavesOnlyAShellOnTheNextRestart() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.launchStore.save(.copilot(sessionID: Self.sessionID))
        do {
            let terminal = RecordingTerminal()
            let controller = fixture.controller(driving: terminal)
            try controller.setTerminalSelected(true)
            let quit = try #require(terminal.agentExit, "The restored agent must be running before the user can quit it.")
            #expect(try fixture.launchStore.load() != nil, "Restoring must not consume the saved launch before the agent quits.")
            quit()
        }

        let terminal = RecordingTerminal()
        let restarted = fixture.controller(driving: terminal)
        try restarted.setTerminalSelected(true)

        #expect(try fixture.launchStore.load() == nil, "The exit event clears the persisted launch.")
        #expect(terminal.shellDirectories.map(\.standardizedFileURL.path) == [fixture.repository.path])
        #expect(terminal.commands.isEmpty, "The next app run must not resume the agent that quit.")
    }

    fileprivate enum ResumeCase: CaseIterable, Sendable {
        case claude, copilot

        var savedLaunch: TerminalAgentLaunch {
            switch self {
            case .claude: .claude
            case .copilot: .copilot(sessionID: GH_250Tests.sessionID)
            }
        }

        var resumeCommands: [[String]] {
            switch self {
            case .claude: [["claude", "--continue"]]
            case .copilot:
                [["copilot", "--resume", GH_250Tests.sessionID],
                 ["copilot", "--resume=\(GH_250Tests.sessionID)"]]
            }
        }
    }

    @MainActor
    private final class RecordingTerminal: TerminalSessionDriving {
        private(set) var shellDirectories: [URL] = []
        private(set) var commands: [(argv: [String], directory: URL)] = []
        private(set) var agentExit: (@MainActor () -> Void)?

        func openShell(in directory: URL) throws {
            shellDirectories.append(directory)
        }

        func runAgent(_ argv: [String], onExit: @escaping @MainActor () -> Void) throws {
            let directory = try #require(shellDirectories.last, "The shell must be opened before submitting an agent command.")
            commands.append((argv, directory))
            agentExit = onExit
        }
    }

    private struct Fixture {
        let root: URL
        let repository: URL

        init() throws {
            let temporaryDirectory = ProcessInfo.processInfo.environment["TMPDIR"]
                .map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
            root = temporaryDirectory.appending(path: "gh-250-\(UUID().uuidString)", directoryHint: .isDirectory)
            repository = root.appending(path: "repo with spaces", directoryHint: .isDirectory).standardizedFileURL
            try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        }

        var launchStore: TerminalAgentLaunchStore { launchStore(for: "repo") }

        func launchStore(for identity: String) -> TerminalAgentLaunchStore {
            let support = root.appending(path: "support", directoryHint: .isDirectory)
            return TerminalAgentLaunchStore(directory: RepositoryStorage.directory(for: identity, in: support))
        }

        @MainActor
        func controller(driving terminal: RecordingTerminal) -> TerminalRestoreController {
            TerminalRestoreController(repository: repository, launchStore: launchStore, terminal: terminal)
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
