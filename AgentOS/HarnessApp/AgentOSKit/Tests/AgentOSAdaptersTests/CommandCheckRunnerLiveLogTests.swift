import AgentOSAdapters
import AgentOSCore
import Foundation
import Testing

@Suite("Command check runner live log")
struct CommandCheckRunnerLiveLogTests {
    @Test func eachCommandAndItsOutputIsAppendedToTheLiveLog() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "live-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appending(path: "run.log")
        try "started\n".write(to: log, atomically: true, encoding: .utf8)
        let runner = CommandCheckRunner(config: RepoConfig(
            build: .init(command: "echo building"), test: .init(command: "echo testing; exit 3")))

        let output = await runner.runChecks(in: directory, only: nil, log: log)

        #expect(!output.passed)
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines == ["started", "$ echo building", "building", "$ echo testing; exit 3", "testing", "exit status 3"])
    }
}
