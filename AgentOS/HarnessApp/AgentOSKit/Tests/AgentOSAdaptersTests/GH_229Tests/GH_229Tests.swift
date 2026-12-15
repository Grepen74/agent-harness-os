// Expected API: AgentTeam.runtime is the AgentRuntime used by the team's runtime-backed roles.
// It supplies name and version(in:) to RepositorySession. Tests use run(_:) with a prompt and
// directory, and a successful AgentRuntimeResult(output:). The existing runConfigurationRecorded
// payload and EventKind.summary expose the persisted identity, fingerprint and ledger row text.
import Foundation
import Testing
@testable import AgentOSAdapters
@testable import AgentOSCore
import AgentOSTestSupport

@Suite struct GH_229Tests {
    @Test
    func copilotRecordsTheCLIVersionAndDisplaysItInTheLedger() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.copilot(output: "GitHub Copilot CLI 1.0.114")

        try await Self.diagnose(in: session)
        let configuration = try #require(try await Self.configurations(in: session).first)
        #expect(configuration.parts.agentRuntimeName == "copilot")
        #expect(configuration.parts.agentRuntimeVersion == "1.0.114")
        #expect(configuration.description.contains("copilot 1.0.114"))
    }

    @Test(arguments: [
        ("No version available", 0),
        ("1.0.114", 7),
    ])
    func copilotRecordsUnknownWhenItsVersionCannotBeRead(output: String, status: Int) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.copilot(output: output, status: status)

        try await Self.diagnose(in: session)
        let configuration = try #require(try await Self.configurations(in: session).first)
        #expect(configuration.parts.agentRuntimeName == "copilot")
        #expect(configuration.parts.agentRuntimeVersion == "unknown")
        #expect(configuration.description.contains("copilot unknown"))
    }

    @Test(arguments: [("fake", "9.9.9"), ("test-runtime", "7.4.2")])
    func everyRunInTheSessionRecordsTheNameAndVersionItsRuntimeReports(
        name: String, version: String
    ) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.fake(name: name, version: version)

        try await Self.preview(in: session)
        try await Self.diagnose(in: session)

        let configurations = try await Self.configurations(in: session)
        #expect(configurations.contains { $0.parts.role == .decomposer })
        #expect(configurations.contains { $0.parts.role == .diagnoser })
        for configuration in configurations {
            #expect(configuration.parts.agentRuntimeName == name, "\(configuration.parts.role)")
            #expect(configuration.parts.agentRuntimeVersion == version, "\(configuration.parts.role)")
        }
    }

    @Test
    func changingOnlyTheRuntimeNameChangesTheFingerprintOfTheSameRun() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let fake = try fixture.fake(name: "fake", version: "9.9.9")
        let copilot = try fixture.copilot(output: "9.9.9")

        try await Self.diagnose(in: fake)
        try await Self.diagnose(in: copilot)

        let recordedFake = try #require(try await Self.configurations(in: fake).first)
        let recordedCopilot = try #require(try await Self.configurations(in: copilot).first)
        #expect(recordedFake.parts.agentRuntimeName == "fake")
        #expect(recordedCopilot.parts.agentRuntimeName == "copilot")
        #expect(recordedCopilot.parts.agentRuntimeVersion == "9.9.9")
        let fakeComparable = try Self.partsWithoutRuntimeName(recordedFake.parts)
        let copilotComparable = try Self.partsWithoutRuntimeName(recordedCopilot.parts)
        #expect(fakeComparable.isEqual(copilotComparable),
                "Only the runtime name should change between these two recorded runs.")
        #expect(recordedFake.fingerprint != recordedCopilot.fingerprint)
    }

    private static func partsWithoutRuntimeName(_ parts: RunConfigurationParts) throws -> NSDictionary {
        var object = try #require(JSONSerialization.jsonObject(with: Hashing.canonicalJSON(parts)) as? [String: Any])
        object.removeValue(forKey: "agentRuntimeName")
        object["effectivePolicyJSON"] = try JSONSerialization.jsonObject(with: Data(parts.effectivePolicyJSON.utf8))
        return NSDictionary(dictionary: object)
    }

    private struct Configuration {
        let fingerprint: String
        let parts: RunConfigurationParts
        let description: String
    }

    private static func configurations(in session: RepositorySession) async throws -> [Configuration] {
        let events = await session.ledger.allRecords().map(\.event.kind)
        let starts = events.compactMap { event -> (RunID, AgentRole)? in
            switch event {
            case .runStarted(let run, let role): (run, role)
            case .previewStarted(_, _, let run): (run, .decomposer)
            default: nil
            }
        }
        try #require(!starts.isEmpty, "The fixture must exercise actual agent runs.")
        return try starts.map { run, role in
            let matches = events.compactMap { event -> Configuration? in
                guard case .runConfigurationRecorded(let id, let fingerprint, let parts) = event,
                      id == run else { return nil }
                return Configuration(fingerprint: fingerprint, parts: parts, description: event.summary)
            }
            try #require(matches.count == 1, "Expected one configuration for \(role) run \(run).")
            let configuration = try #require(matches.first)
            #expect(configuration.parts.role == role)
            return configuration
        }
    }

    private static let fixtureAnswer = "Read the fixture escalation"

    private static func diagnose(in session: RepositorySession) async throws {
        try await withHangGuard("recording a run with the session's diagnoser") {
            let id = "diagnosis"
            let spec = NodeSpec(id: id, parent: nil, kind: .leaf, title: "Diagnose a blocked run",
                                intent: "Explain the failure", acceptanceCriteria: ["Suggest the next step"])
            try FileManager.default.createDirectory(at: session.workspace.worktree(for: id),
                                                    withIntermediateDirectories: true)
            try await session.ledger.append([
                LedgerEvent(node: id, by: .human("Fixture owner"), kind: .nodeCreated(spec: spec, ticket: id)),
                LedgerEvent(node: id, by: .reconciler, kind: .flagSet(.escalated, reason: "Fixture escalation")),
            ])
            let node = try #require(await session.ledger.workingState().nodes[id])
            _ = try await session.reconciler.diagnose(node)
            let records = await session.ledger.records(for: id)
            try #require(records.contains {
                if case .diagnosisRecorded(_, let diagnosis) = $0.event.kind {
                    return diagnosis.nextStep == Self.fixtureAnswer
                }
                return false
            }, "The diagnosis result must come from the fixture runtime.")
        }
    }

    private static func preview(in session: RepositorySession) async throws {
        try await withHangGuard("recording a preview with the session's decomposer") {
            let human = Participant.human("Fixture owner")
            let ticket = try #require(await session.tracker.newTicket(
                title: "Preview the work", description: "Propose a leaf", acceptanceCriteria: ["Show the proposal"],
                blockedBy: [], by: human))
            await session.tracker.addLabel("harness:preview", to: ticket.key, by: human)
            var report = RoundReport()
            await session.reconciler.intakeSignals(&report, waitingForPreviews: true)
            let preview = try #require(await session.ledger.workingState().previews[ticket.key], "\(report.actions)")
            #expect(preview.proposal.contains { $0.title == Self.fixtureAnswer })
        }
    }

    private struct FakeRuntime: AgentRuntime {
        let name: String
        let reportedVersion: String

        func version(in directory: URL) -> String? { reportedVersion }

        func run(_ request: AgentRuntimeRequest) async throws -> AgentRuntimeResult {
            AgentRuntimeResult(output: GH_229Tests.fixtureAnswer)
        }
    }

    private struct FixtureRoles: Decomposer, Diagnoser, TestAuthor, Implementer {
        let runtime: any AgentRuntime
        let directory: URL

        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown {
            let result = try await runtime.run(.init(prompt: request.spec.title, directory: directory))
            return Breakdown(children: [ChildProposal(title: result.output, acceptanceCriteria: ["Explain it"])])
        }

        func diagnose(_ request: DiagnosisRequest) async throws -> Diagnosis {
            let result = try await runtime.run(.init(prompt: request.title, directory: directory))
            return Diagnosis(cause: "Fixture diagnosis", nextStep: result.output)
        }

        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("This fixture does not write tests.")
        }

        func implement(_ task: AgentTask) async throws -> AgentReport {
            throw AgentFailure("This fixture does not implement changes.")
        }
    }

    private struct Fixture {
        let directory: URL
        let config: RepoConfig
        let policy: EffectivePolicy

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "GH-229-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // A preview can run without a snapshot; do not let Git discover an enclosing checkout.
            try "gitdir: unavailable\n".write(to: directory.appending(path: ".git"),
                                               atomically: true, encoding: .utf8)
            config = RepoConfig(test: .init(command: "true"),
                                leafTests: .init(target: "FixtureTests", folder: "Tests/FixtureTests"))
            var settings = HarnessSettings()
            settings.agentGuard = .off
            policy = EffectivePolicy.resolve(harness: settings, repo: config, defaultBranch: "main")
        }

        func fake(name: String, version: String) throws -> RepositorySession {
            let runtime = FakeRuntime(name: name, reportedVersion: version)
            let roles = FixtureRoles(runtime: runtime, directory: directory)
            var team = AgentTeam(name: "Fixture team", decomposer: roles, testAuthor: roles, implementer: roles)
            team.diagnoser = roles
            team.runtime = runtime
            return try session(team)
        }

        func copilot(output: String, status: Int = 0) throws -> RepositorySession {
            let executable = directory.appending(path: "copilot")
            try """
                #!/bin/sh
                if [ "$#" -eq 1 ] && [ "$1" = "--version" ]; then
                    printf '%s\\n' '\(output)'
                    exit \(status)
                fi
                [ "$1" = "-p" ] || exit 64
                printf '%s\\n' '{"cause":"Fixture diagnosis","nextStep":"\(GH_229Tests.fixtureAnswer)"}'
                """.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            return try session(RepositorySession.copilotTeam(executable: executable.path, policy: policy))
        }

        private func session(_ team: AgentTeam) throws -> RepositorySession {
            var team = team
            team.runSettings = { _ in AgentRunSettings(model: "fixture-model", effort: "high") }
            let location = RepositoryLocation(root: directory, identity: "GH-229", branch: "main",
                                              commit: "aabbccddeeff00112233445566778899aabbccddee")
            return try RepositorySession(
                location: location, storage: directory.appending(path: UUID().uuidString),
                ledger: Ledger(), config: config, policy: policy, team: team,
                tracker: LocalTracker(project: "GH-229", store: nil),
                harnessBuild: HarnessBuild(commit: nil, modified: false))
        }

        func cleanUp() {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Could not remove fixture: \(error)") }
        }
    }
}
