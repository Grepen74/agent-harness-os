import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

extension GH_230Tests {
    struct CLIProbe: Sendable {
        private let directory: URL
        private let marker = "runtime-executable-\(UUID().uuidString)"
        var executable: URL { directory.appending(path: "copilot") }

        init() throws {
            let scratch = ProcessInfo.processInfo.environment["GH230_TEST_SCRATCH"]
                .map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
            directory = scratch.appending(path: "GH-230-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let script = """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
                printf '%s\\n' 'GitHub Copilot CLI 1.0.50'
                exit 0
            fi
            /bin/cat <<'REPLY'
            {"children":[{"title":"\(marker)","acceptanceCriteria":["A local fixture ran"],"touches":[]}],"passed":true,"findings":[],"cause":"\(marker)","nextStep":"Inspect the fixture result."}
            REPLY
            """
            try script.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func remove() {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Could not remove Copilot probe directory: \(error)") }
        }

        func expectAllRolesUseExecutable(_ team: AgentTeam) async throws {
            let owner = try #require(team.owner, "Single-owner policy should supply an owner.")
            let diagnoser = try #require(team.diagnoser, "The session should supply a diagnoser.")
            let reviewer = try #require(team.reviewer, "The default AI reviewer should be available.")
            let spec = NodeSpec(id: "wn-fixture", kind: .leaf, title: "Runtime fixture", intent: "Exercise the role team",
                                acceptanceCriteria: ["The local CLI runs"], touches: ["Component"])
            let scratch = directory.appending(path: "scratch")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)

            try await observe("decomposer") { log in
                let result = try await team.decomposer.proposeChildren(BreakdownRequest(spec: spec, log: log, codebase: directory))
                #expect(result.children.contains { $0.title == marker })
            }
            try await observe("test author") { log in
                _ = try await team.testAuthor.writeAcceptanceTests(task(spec, log: log, scratch: scratch))
            }
            try await observe("implementer") { log in
                _ = try await team.implementer.implement(task(spec, log: log, scratch: scratch))
            }
            try await observe("owner") { log in
                _ = try await owner.own(task(spec, log: log, scratch: scratch))
            }
            for stage in [ReviewStage.acceptanceTests, .change] {
                try await observe("reviewer-\(stage.rawValue)") { log in
                    let result = try await reviewer.review(ReviewRequest(
                        stage: stage, spec: spec, acceptanceTests: [:], context: ReviewContext(
                            baseBranch: "main", commit: "candidate", fullDiff: "", changedFiles: [],
                            recentChanges: [], uiEvidence: nil), directory: directory, log: log))
                    #expect(result.passed)
                }
            }
            try await observe("diagnoser") { log in
                let result = try await diagnoser.diagnose(DiagnosisRequest(
                    ticketKey: "fixture", title: spec.title, acceptanceCriteria: spec.acceptanceCriteria,
                    escalation: "Explain the fixture", history: [], logs: [], directory: directory, log: log))
                #expect(result.cause == marker)
            }
        }

        private func task(_ spec: NodeSpec, log: URL, scratch: URL) -> AgentTask {
            AgentTask(spec: spec, run: log.deletingPathExtension().lastPathComponent, directory: directory,
                      testFolder: "Tests/FixtureTests", scratchDirectory: scratch, log: log)
        }

        private func observe(_ role: String, run: @escaping @Sendable (URL) async throws -> Void) async throws {
            let log = directory.appending(path: "\(role).log")
            try await withHangGuard("Copilot runtime fixture: \(role)") { try await run(log) }
            let text = try String(contentsOf: log, encoding: .utf8)
            #expect(text.contains(marker), "\(role) must actually invoke the selected Copilot executable.")
        }
    }
}
