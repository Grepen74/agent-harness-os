// Expected API: TerminalAgentLaunchRecorder takes one repository's storage directory.
// The terminal reports observed process starts (PID, executable name, argv without argv[0],
// and foreground status), process exits, and teardown before terminating its processes.
// savedLaunch() reads the persisted executable and resume arguments, if any.

import AgentOSAdapters
import Foundation
import Testing

@Suite struct GH_249Tests {
    @Test(arguments: ["claude", "copilot"], [true, false])
    func foregroundAgentSavesItsToolAndResumeArguments(tool: String, explicitResume: Bool) throws {
        try Self.withStorageRoot { root in
            let recorder = TerminalAgentLaunchRecorder(storageDirectory: root)
            let resume = ["--resume", "6b5ae311-c82d-4a84-90cb-a313a4de5649"]
            let nextResume = ["--resume", "117cf3c0-4ea4-4e48-adeb-1084113d42ad"]
            let arguments = ["--model", "test-model"] + (explicitResume ? resume : [])

            try recorder.processStarted(pid: 101, executable: tool, arguments: resume, isForeground: false)
            #expect(try recorder.savedLaunch() == nil, "A background agent must not be recorded.")
            try recorder.processExited(pid: 101)

            try recorder.processStarted(pid: 102, executable: tool, arguments: arguments, isForeground: true)

            let saved = try #require(try recorder.savedLaunch(), "A foreground \(tool) process must be recorded.")
            #expect(saved.executable == tool)
            #expect(saved.arguments == (explicitResume ? resume : ["--continue"]))

            recorder.terminalWillClose()
            let reopened = TerminalAgentLaunchRecorder(storageDirectory: root)
            let nextTool = tool == "claude" ? "copilot" : "claude"
            try reopened.processStarted(pid: 103, executable: nextTool, arguments: nextResume, isForeground: true)

            let replacement = try #require(try reopened.savedLaunch(), "The latest foreground agent must be saved.")
            #expect(replacement.executable == nextTool)
            #expect(replacement.arguments == nextResume)
        }
    }

    @Test(arguments: ["claude", "copilot"])
    func agentExitWhileTerminalRemainsOpenClearsSavedLaunch(tool: String) throws {
        try Self.withStorageRoot { root in
            let recorder = TerminalAgentLaunchRecorder(storageDirectory: root)
            try recorder.processStarted(pid: 201, executable: tool, arguments: [], isForeground: true)
            _ = try #require(try recorder.savedLaunch(), "The agent must be recorded before it exits.")

            try recorder.processStarted(pid: 202, executable: "echo", arguments: [], isForeground: false)
            try recorder.processExited(pid: 202)
            #expect(try recorder.savedLaunch() != nil, "An unrelated process exit must not clear the running agent.")

            try recorder.processExited(pid: 201)

            #expect(try recorder.savedLaunch() == nil, "The agent's own exit must clear the launch.")
            #expect(try TerminalAgentLaunchRecorder(storageDirectory: root).savedLaunch() == nil,
                    "Clearing the saved launch must persist.")
        }
    }

    @Test
    func terminalTeardownKeepsTheLaunchEvenWhenTheAgentExitIsDelivered() throws {
        try Self.withStorageRoot { root in
            let resume = ["--resume", "1af29f48-8c12-42eb-9c00-5b5bc6778550"]
            do {
                let recorder = TerminalAgentLaunchRecorder(storageDirectory: root)
                try recorder.processStarted(pid: 301, executable: "copilot", arguments: resume, isForeground: true)
                _ = try #require(try recorder.savedLaunch(), "The agent must be recorded before terminal teardown.")

                recorder.terminalWillClose()
                #expect(try recorder.savedLaunch() != nil, "Window close or app quit must not clear the launch.")
                try recorder.processExited(pid: 301)
            }

            let reopened = TerminalAgentLaunchRecorder(storageDirectory: root)
            let saved = try #require(try reopened.savedLaunch(), "An exit caused by teardown must not clear the launch.")
            #expect(saved.executable == "copilot")
            #expect(saved.arguments == resume)
        }
    }

    @Test
    func launchesSurviveReopeningAndRecordingOrClearingOneRepoLeavesTheOtherAlone() throws {
        try Self.withStorageRoot { root in
            let firstRepo = RepositoryStorage.directory(for: "repo-one", in: root)
            let secondRepo = RepositoryStorage.directory(for: "repo-two", in: root)
            for directory in [firstRepo, secondRepo] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            let resume = ["--resume", "322a9320-b834-4a68-b357-d8aac106aae1"]
            do {
                let first = TerminalAgentLaunchRecorder(storageDirectory: firstRepo)
                let second = TerminalAgentLaunchRecorder(storageDirectory: secondRepo)

                try first.processStarted(pid: 401, executable: "claude", arguments: [], isForeground: true)
                #expect(try second.savedLaunch() == nil, "Recording in the first repo must not populate the other.")
                try second.processStarted(pid: 402, executable: "copilot", arguments: resume, isForeground: true)
                first.terminalWillClose()
                second.terminalWillClose()
            }

            let first = TerminalAgentLaunchRecorder(storageDirectory: firstRepo)
            let second = TerminalAgentLaunchRecorder(storageDirectory: secondRepo)
            let firstRestored = try #require(try first.savedLaunch(), "The first repo's launch must survive reopening.")
            #expect(firstRestored.executable == "claude")
            #expect(firstRestored.arguments == ["--continue"])
            let secondRestored = try #require(try second.savedLaunch(), "The second repo's launch must survive reopening.")
            #expect(secondRestored.executable == "copilot")
            #expect(secondRestored.arguments == resume)

            try first.processStarted(pid: 403, executable: "claude", arguments: [], isForeground: true)
            try first.processExited(pid: 403)

            #expect(try TerminalAgentLaunchRecorder(storageDirectory: firstRepo).savedLaunch() == nil)
            let untouched = try #require(try TerminalAgentLaunchRecorder(storageDirectory: secondRepo).savedLaunch())
            #expect(untouched.executable == "copilot")
            #expect(untouched.arguments == resume)
        }
    }

    @Test
    func ordinaryForegroundCommandsNeitherRecordNorClearAnAgentLaunch() throws {
        try Self.withStorageRoot { root in
            let resume = ["--resume", "ca79f5bc-e01a-42d8-a526-09bdb4672c75"]
            do {
                let recorder = TerminalAgentLaunchRecorder(storageDirectory: root)
                try recorder.processStarted(pid: 501, executable: "echo",
                                            arguments: ["claude"] + resume, isForeground: true)
                #expect(try recorder.savedLaunch() == nil, "An agent name in argv does not make echo an agent.")
                try recorder.processExited(pid: 501)
                try recorder.processStarted(pid: 502, executable: "copilot",
                                            arguments: resume, isForeground: true)
                recorder.terminalWillClose()
            }

            let reopened = TerminalAgentLaunchRecorder(storageDirectory: root)
            _ = try #require(try reopened.savedLaunch(), "The earlier launch must be present before the ordinary command.")
            try reopened.processStarted(pid: 503, executable: "copilot-helper", arguments: [], isForeground: true)
            let during = try #require(try reopened.savedLaunch(), "An ordinary command must not clear the previous launch.")
            #expect(during.executable == "copilot")
            #expect(during.arguments == resume)

            try reopened.processExited(pid: 503)

            let after = try #require(try reopened.savedLaunch(), "An ordinary command's exit must not clear the launch.")
            #expect(after.executable == "copilot")
            #expect(after.arguments == resume)
        }
    }

    private static func withStorageRoot(_ run: (URL) throws -> Void) throws {
        let directory = URL.temporaryDirectory.appending(path: "GH-249-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try run(directory)
    }
}
