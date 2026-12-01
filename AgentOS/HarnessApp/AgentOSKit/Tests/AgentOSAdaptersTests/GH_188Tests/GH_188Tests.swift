// API: RepositorySession.copilotTeam(executable:policy:) supplies a CopilotOwner via AgentTeam.owner
// for Policy.pipeline == .singleOwner. CopilotOwner.prompt(for:) takes an AgentTask whose
// testsLocked flag defaults to false. The owner uses the implementer CLI configuration and
// the existing runStarted / agentConfigured ledger claim for the "owner" role.

@testable import AgentOSAdapters
@testable import AgentOSCore
import Foundation
import Testing

@Suite
struct GH_188Tests {
    @Test func singleOwnerRepositoryTeamHasACopilotOwner() {
        let team = Self.team(for: Self.policy(.singleOwner))
        #expect(team.owner is CopilotOwner)
    }

    @Test func unlockedOwnerPromptCombinesTestAuthoringAndImplementation() {
        let task = Self.task()
        let prompt = Self.instructions(CopilotOwner.prompt(for: task))
        let required = [
            "\(task.testFolder)/\(task.spec.testTarget).swift",
            "acceptance criterion",
            "source text",
            "protected paths",
            "updatedTests",
            ".agentos-report.json",
            #""questions""#,
            #""assumptions""#,
            #""expectedAPI""#,
            "acceptanceCriterionProofs",
        ]
        let missing = required.filter { !prompt.contains($0) }
        #expect(missing.isEmpty, "Missing test-author rules or report fields: \(missing)")
        #expect(Self.matches(Self.testWritingInstruction, in: prompt),
                "The owner must author the leaf's acceptance tests.")
        #expect(Self.matches(#"(?i)\b(?:no|never|don't|do not|avoid)\b[^.!?]{0,40}\b(?:fixed )?sleeps?\b"#, in: prompt),
                "The owner must follow the test author's rule against timing-dependent tests.")
        #expect(Self.matches(#"(?i)(?<!don't )(?<!do not )(?<!never )\b(?:implement (?:the|this|your)|write the implementation|make the tests.{0,100}pass)\b"#,
                             in: prompt), "The owner must implement the change, not just write tests.")
        #expect(!prompt.contains("Don't implement the work item"))
        #expect(prompt.contains(Self.leafBranch), "The owner's prompt must preserve the branch context.")
    }

    @Test(arguments: Guesswork.allCases)
    func ownerPromptUsesTheEffectiveGuesswork(_ guesswork: Guesswork) {
        let prompt = Self.instructions(CopilotOwner.prompt(for: Self.task(guesswork: guesswork))).lowercased()
        let citation = "<choice> (follows <path>: <symbol or section>)"
        let askAboutEverything = #"(?:do not assume|must not assume|anything.{0,90}is a question)"#
        let reportInternalAssumptions = #"(?:internal names|names, structure|details users don't see).{0,110}assumption"#
        switch guesswork {
        case .ask:
            #expect(Self.matches(askAboutEverything, in: prompt))
            #expect(!Self.matches(reportInternalAssumptions, in: prompt))
            #expect(!prompt.contains(citation))
        case .assumeAndReport:
            #expect(Self.matches(#"(?:ask a question|never guess).{0,140}(?:users will observe|user.visible)"#, in: prompt))
            #expect(Self.matches(reportInternalAssumptions, in: prompt))
            #expect(!Self.matches(askAboutEverything, in: prompt))
            #expect(!prompt.contains(citation))
        case .autonomous:
            #expect(prompt.contains(citation), "Repository conventions must be cited for user-visible assumptions.")
            #expect(prompt.contains("every question has a suggestion"))
            #expect(prompt.contains("no suggestion"))
        }
    }

    @Test func lockedOwnerPromptProhibitsEditingTestsAndRequiresABrokenTestReport() {
        let prompt = Self.instructions(CopilotOwner.prompt(for: Self.task(testsLocked: true)))
        #expect(Self.matches(Self.readOnlyTestsInstruction, in: prompt), "Locked tests must not be edited.")
        #expect(Self.matches(Self.brokenTestInstruction, in: prompt),
                "If the tests are broken, the owner must report one instead of changing it.")
        #expect(prompt.contains(#""brokenTest""#))
        #expect(prompt.contains(#""testName""#))
        #expect(prompt.contains(".agentos-report.json"))
    }

    @Test(arguments: [
        "Review finding: the footer must retain the selected units.",
        "Sample.swift:42:7: error: cannot convert Quantity to DisplayValue",
        "Own-suite check failed: SampleSuite.displaysSelectedUnits",
    ])
    func ownerPromptIncludesThePreviousFailure(_ failure: String) {
        let prompt = Self.instructions(CopilotOwner.prompt(for: Self.task(previousFailure: failure)))
        #expect(prompt.contains(failure))
    }

    @Test func ownerRunsUseAndRecordImplementerSettings() async throws {
        var harness = HarnessSettings()
        harness.offeredModels = ["author-model", "builder-model"]
        harness.models = AgentModels(testAuthor: "author-model", implementer: "author-model")
        harness.efforts = AgentEfforts(testAuthor: .low, implementer: .medium)
        harness.agentTimeouts = ["testAuthor": 345, "implementer": 456]
        let config = try RepoConfig.parse("""
            {
                "test": {"command": "swift test"},
                "leafTests": {"target": "Checks", "folder": "Tests/Checks"},
                "agents": {
                    "models": {"implementer": "builder-model"},
                    "efforts": {"implementer": "high"},
                    "timeouts": {"implementer": 765}
                }
            }
            """).config
        let policy = Self.policy(.singleOwner, harness: harness, repo: config)
        let team = Self.team(for: policy)
        let location = RepositoryLocation(
            root: Self.directory, identity: "copilot-owner-fixture", branch: "main", commit: "base")
        let session = try RepositorySession(
            location: location, storage: Self.directory.appending(path: "storage"),
            ledger: Ledger(), config: config, policy: policy, team: team,
            harnessBuild: HarnessBuild(commit: nil, modified: false))
        let settings = AgentRunSettings(model: "builder-model", effort: "high")
        try await Self.expectClaim(in: session, role: .implementer, settings: settings)

        let owner = try #require(team.owner as? CopilotOwner, "The repository team has no Copilot owner.")
        #expect(owner.cli.model == settings.model)
        #expect(owner.cli.effort?.rawValue == settings.effort)
        #expect(owner.cli.timeout == .seconds(765))
        let role = try #require(AgentRole(rawValue: "owner"))
        try await Self.expectClaim(in: session, role: role, settings: settings)
    }

    @Test func relayTeamKeepsTheSeparateTestAuthorAndImplementerPrompts() throws {
        let team = Self.team(for: Self.policy(.relay))
        #expect(team.owner == nil)
        try #require(team.testAuthor is CopilotTestAuthor)
        try #require(team.implementer is CopilotImplementer)
        let failure = "Earlier check: SampleSuite.displaysSelectedUnits"
        let api = "Quantity.displayUnits: String"
        let task = Self.task(previousFailure: failure, expectedAPI: [api])
        let author = Self.instructions(CopilotTestAuthor.prompt(for: task))
        #expect(author.contains("test author agent"))
        #expect(Self.matches(Self.testWritingInstruction, in: author))
        #expect(author.contains("\(task.testFolder)/\(task.spec.testTarget).swift"))
        #expect(author.contains("Don't implement the work item"))
        #expect(author.contains(failure))

        let implementer = Self.instructions(CopilotImplementer.prompt(for: task))
        #expect(implementer.contains("implementer agent"))
        #expect(implementer.contains("Make the tests in \(task.testFolder)/ pass"))
        #expect(Self.matches(Self.readOnlyTestsInstruction, in: implementer))
        #expect(Self.matches(Self.brokenTestInstruction, in: implementer))
        #expect(implementer.contains(failure))
        #expect(implementer.contains(api))
    }

    private static let directory = URL(filePath: "/nonexistent-gh-188-fixture", directoryHint: .isDirectory)
    private static let leafBranch = "agentos/wn-Owner-Inputs"
    private static let testWritingInstruction = #"(?i)\b(?:write|add|create) (?:[^ ]+ ){0,3}acceptance tests\b"#
    private static let readOnlyTestsInstruction =
        #"(?i)(?:\btests\b[^.!?]{0,40}\b(?:read[- ]only|remain locked)\b|\b(?:do not|don't|must not|may not|never)\s+(?:change|edit|modify)\b[^.!?]{0,45}\btests\b)"#
    private static let brokenTestInstruction =
        #"(?i)(?<!don't )(?<!do not )\breport\b[^.!?]{0,55}\bbroken (?:acceptance )?test\b"#

    private static func task(
        guesswork: Guesswork = .assumeAndReport, previousFailure: String? = nil,
        expectedAPI: [String] = [], testsLocked: Bool = false
    ) -> AgentTask {
        let spec = NodeSpec(id: "wn-Owner-Inputs", parent: nil, kind: .leaf, title: "Display units",
                            intent: "Show the selected display units",
                            acceptanceCriteria: ["The footer shows the selected units"], touches: ["Display"])
        return AgentTask(spec: spec, run: "owner-inputs", directory: Self.directory,
                         testFolder: "Tests/Checks/OwnerInputs",
                         scratchDirectory: Self.directory.appending(path: ".agentos/scratch/owner-inputs"),
                         context: "The current working copy is the leaf's branch \(Self.leafBranch).",
                         previousFailure: previousFailure, guesswork: guesswork, expectedAPI: expectedAPI,
                         testsLocked: testsLocked)
    }

    private static func policy(
        _ pipeline: LeafPipeline, harness: HarnessSettings = HarnessSettings(), repo: RepoConfig? = nil
    ) -> EffectivePolicy {
        var policy = EffectivePolicy.resolve(harness: harness, repo: repo, defaultBranch: "main")
        policy.policy.pipeline = pipeline
        return policy
    }

    private static func team(for policy: EffectivePolicy) -> AgentTeam {
        RepositorySession.copilotTeam(executable: Self.directory.appending(path: "copilot").path, policy: policy)
    }

    private static func instructions(_ prompt: String) -> String {
        (prompt.range(of: "<<<SPEC").map { prompt[..<$0.lowerBound] } ?? prompt[...])
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func expectClaim(
        in session: RepositorySession, role: AgentRole, settings: AgentRunSettings
    ) async throws {
        let run = "claim-\(role.rawValue)"
        let claim = try await session.reconciler.agentRunStarted(run, role)
        try await session.ledger.append(claim.map { LedgerEvent(node: nil, by: .reconciler, kind: $0) })
        let recorded = await session.ledger.allRecords().map(\.event.kind)
        #expect(recorded.contains {
            guard case .runStarted(let id, let startedRole) = $0 else { return false }
            return id == run && startedRole == role
        })
        #expect(recorded.contains {
            guard case .agentConfigured(let id, let recordedSettings) = $0 else { return false }
            return id == run && recordedSettings == settings
        }, "The \(role.rawValue) run must record the model and effort it started with.")
    }
}
