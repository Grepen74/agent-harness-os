// API: RuntimeDecomposer, RuntimeTestAuthor, RuntimeImplementer, RuntimeOwner, RuntimeReviewer and
// RuntimeDiagnoser take an AgentRuntime and AgentRuntimeConfiguration, expose their bound runtime,
// and keep the existing role protocols. AgentRuntime.run(_:) is async throws; failed and timedOut outcomes
// carry a reason. Write roles still consume .agentos-report.json.
// AC1's source-only part (no Copilot flags, model names, credit units or hook formats in the roles)
// and the corresponding source-only parts of parent GH-101 AC2/AC3 are checked in the implementation diff.

@testable import AgentOSAdapters
@testable import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite
struct GH_228Tests {
    @Test(arguments: Job.allCases)
    private func eachRoleSendsItsPromptAndRunOptionsToTheInjectedRuntime(_ job: Job) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let runtime = fixture.runtime(for: job)
        _ = try await withHangGuard("run \(job)") { try await fixture.run(job, on: runtime) }

        let calls = await runtime.calls
        let call = try #require(calls.first, "The role must start through its injected runtime")
        #expect(calls.count == 1, "A usable answer should not need a second run")
        let request = call.request
        let config = fixture.configuration(for: job)
        #expect(request.workingDirectory == fixture.directory)
        #expect(request.log == fixture.liveLog)
        #expect(request.model == config.model)
        #expect(request.effort == config.effort)
        #expect(request.fallbackModels == config.fallbackModels)
        #expect(request.fallbackEfforts == config.fallbackEfforts)
        #expect(Set(request.deniedTools) == Set(config.deniedTools))
        #expect(Set(request.protectedPaths) == Set(config.protectedPaths))
        #expect(request.guardRules.mode == .enforce)
        #expect(request.timeout == config.timeout)

        var diagnosisLogs: [URL] = []
        if job == .diagnoser {
            let copiedLog = try #require(call.copiedLog, "The diagnoser must supply a readable copy of the input log")
            #expect(copiedLog.contents == Fixture.diagnosisHistory)
            #expect(copiedLog.url.path != fixture.historyLog.path)
            #expect(request.extraReadableDirectories.map(\.path) == [copiedLog.url.deletingLastPathComponent().path])
            diagnosisLogs = [copiedLog.url]
        } else {
            #expect(request.extraReadableDirectories == config.extraReadableDirectories)
        }
        let expectedPrompt = fixture.existingPrompt(for: job, diagnosisLogs: diagnosisLogs)
        #expect(request.prompt.utf8.elementsEqual(expectedPrompt.utf8), "Prompt text changed for \(job)")

        let rules = request.guardRules
        #expect(rules.role == job.guardRole)
        #expect(rules.scope.directory == fixture.directory)
        #expect(rules.scope.extraReadableDirectories == request.extraReadableDirectories)
        #expect(Set(rules.scope.protectedPaths) == Set(config.protectedPaths))
        if job.writesReport {
            #expect(rules.scope.recordedTestFiles.contains(Fixture.testFile))
            #expect(rules.scope.testsLocked == fixture.task(for: job).testsLocked)
        }
        func write(_ path: String) -> AgentGuardDecision {
            AgentGuardRule.evaluate(role: rules.role, scope: rules.scope,
                                    call: AgentToolCall(kind: .write, paths: [path])).decision
        }
        #expect(write("Protected/config.json") == .deny)
        switch job {
        case .testAuthor:
            #expect(write(Fixture.testFile) == .allow)
        case .implementer, .owner:
            #expect(write(Fixture.testFile) == .deny)
            #expect(write("Sources/Display/Units.swift") == .allow)
            #expect(write("Sources/Unplanned.swift") == .warn)
        case .acceptanceReview, .changeReview, .verificationReview, .diagnoser:
            #expect(write("Sources/Display/Units.swift") == .deny)
        case .decomposer:
            break
        }
    }

    @Test(arguments: Job.allCases)
    private func eachRoleReturnsTheFakeRuntimesScriptedResult(_ job: Job) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let runtime = fixture.runtime(for: job)
        let result = try await withHangGuard("parse \(job)") { try await fixture.run(job, on: runtime) }

        switch (job, result) {
        case (.decomposer, .breakdown(let breakdown)):
            let child = try #require(breakdown.children.first, "The runtime supplied a child proposal")
            #expect(breakdown.children.count == 1)
            #expect(child.title == "Show the chosen units")
            #expect(child.acceptanceCriteria == ["The total uses the selected units."])
            #expect(child.predictedPaths == ["Sources/Display/Units.swift"])
            #expect(breakdown.report.assumptions == ["Reuse the total formatter."])
        case (.testAuthor, .report(let report)), (.implementer, .report(let report)), (.owner, .report(let report)):
            #expect(report == fixture.report(for: job), "The role must read the report written during the runtime call")
        case (.acceptanceReview, .review(let review)), (.changeReview, .review(let review)),
             (.verificationReview, .review(let review)):
            #expect(review.passed == (job == .verificationReview))
            #expect(review.findings == fixture.findings(for: job))
            #expect(review.followUps == ["Check the display contrast separately."])
        case (.diagnoser, .diagnosis(let diagnosis)):
            #expect(diagnosis.cause == "The formatter selected the wrong units.")
            #expect(diagnosis.nextStep == "Clarify the desired units and add harness:retry.")
        default:
            Issue.record("Unexpected result for \(job): \(result)")
        }
    }

    @Test(arguments: Job.allCases)
    private func eachRoleRecordsUsageAndActualModelAndEffort(_ job: Job) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let runtime = fixture.runtime(for: job)
        let recording = AgentRunRecording(runID: "role-\(job.rawValue)")
        let result = try await AgentRunRecording.$current.withValue(recording) {
            try await withHangGuard("record \(job)") { try await fixture.run(job, on: runtime) }
        }

        #expect(recording.usage == fixture.usage(for: job))
        let settings: AgentRunSettings?
        if case .review(let result) = result { settings = result.settings }
        else { settings = recording.fellBack }
        #expect(settings?.model == fixture.actualSettings(for: job).model)
        #expect(settings?.effort == fixture.actualSettings(for: job).effort)
    }

    @Test
    func nestedVerificationReviewAddsUsageWithoutReplacingTheEnclosingSettings() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let implementer = fixture.runtime(for: .implementer)
        let reviewer = fixture.runtime(for: .verificationReview)
        let recording = AgentRunRecording(runID: "enclosing-run")
        let result = try await AgentRunRecording.$current.withValue(recording) {
            try await withHangGuard("run and review") {
                _ = try await fixture.run(.implementer, on: implementer)
                return try await fixture.run(.verificationReview, on: reviewer)
            }
        }

        #expect(recording.usage == RunUsage(costs: [.usd: 0.375], inputTokens: 475, outputTokens: 90))
        #expect(recording.fellBack?.model == fixture.actualSettings(for: .implementer).model)
        #expect(recording.fellBack?.effort == fixture.actualSettings(for: .implementer).effort)
        guard case .review(let review) = result else { Issue.record("Missing verification verdict"); return }
        #expect(review.settings?.model == fixture.actualSettings(for: .verificationReview).model)
        #expect(review.settings?.effort == fixture.actualSettings(for: .verificationReview).effort)
    }

    @Test
    func verificationRecordsTheNestedReviewUsageAgainstItsOwnRun() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let runtime = fixture.runtime(for: .verificationReview)
        let reviewer = RuntimeReviewer(runtime: runtime, configuration: fixture.configuration(for: .verificationReview))
        let records = try await Self.verifySubmittedChange(in: fixture, with: reviewer)
        let verificationRuns = Self.verificationRuns(in: records)
        try #require(!verificationRuns.isEmpty, "Expected the parent verifier run")
        let review = try #require(records.compactMap { record -> ReviewRecord? in
            guard case .reviewRecorded(let review) = record.event.kind,
                  review.stage == .change, review.result.passed else { return nil }
            return review
        }.first, "The verifier must record the fake runtime's passing review")
        let reviewRun = try #require(review.run)
        #expect(records.contains {
            guard case .jobIssued(let job, _) = $0.event.kind else { return false }
            return job.kind == .agent(.reviewer) && job.run == reviewRun
        }, "The nested reviewer must have its own claimed run")
        #expect(!verificationRuns.contains(reviewRun))
        let usage = records.compactMap { record -> RunUsage? in
            guard case .runUsageRecorded(let run, let usage) = record.event.kind,
                  run == reviewRun else { return nil }
            return usage
        }
        #expect(usage == [fixture.usage(for: .verificationReview)])
        #expect(!records.contains {
            guard case .runUsageRecorded(let run, let usage) = $0.event.kind else { return false }
            return verificationRuns.contains(run) && usage == fixture.usage(for: .verificationReview)
        }, "The parent verifier must not also record the nested review's usage")
    }

    @Test(arguments: Job.allCases, [false, true])
    private func eachRoleEndsWithTheReportedFailureOrTimeout(_ job: Job, timedOut: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let reason = timedOut ? "Fixture runtime hit its run limit" : "Fixture runtime could not complete its run"
        let runtime = fixture.runtime(for: job, outcome: timedOut ? .timedOut(reason) : .failed(reason))
        do {
            _ = try await withHangGuard("propagate \(job) outcome") { try await fixture.run(job, on: runtime) }
            Issue.record("\(job) returned success after the runtime reported: \(reason)")
        } catch let failure as AgentFailure {
            #expect(failure.outOfTime == timedOut)
            #expect(failure.description.contains(reason))
        }
    }

    @Test
    func realRepositoryTeamsBindEveryDefaultRoleToCopilotRuntime() {
        var policy = EffectivePolicy.resolve(harness: HarnessSettings(), repo: nil, defaultBranch: "main")
        policy.policy.pipeline = .singleOwner
        let team = RepositorySession.copilotTeam(executable: "/unused-fixture-copilot", policy: policy)

        #expect((team.decomposer as? RuntimeDecomposer)?.runtime is AgentOSAdapters.CopilotRuntime)
        #expect((team.testAuthor as? RuntimeTestAuthor)?.runtime is AgentOSAdapters.CopilotRuntime)
        #expect((team.implementer as? RuntimeImplementer)?.runtime is AgentOSAdapters.CopilotRuntime)
        #expect((team.owner as? RuntimeOwner)?.runtime is AgentOSAdapters.CopilotRuntime)
        #expect((team.reviewer as? RuntimeReviewer)?.runtime is AgentOSAdapters.CopilotRuntime)
        #expect((team.diagnoser as? RuntimeDiagnoser)?.runtime is AgentOSAdapters.CopilotRuntime)
    }
}

private extension GH_228Tests {
    static func verifySubmittedChange(in fixture: Fixture, with reviewer: any Reviewer) async throws -> [RecordedEvent] {
        let ledger = try Ledger()
        let tracker = LocalTracker(project: "UNITS", store: nil)
        let person = Participant.human("Fixture operator")
        let spec = fixture.spec
        let ticket = await tracker.createTicket(title: spec.title, description: spec.intent,
                                                acceptanceCriteria: spec.acceptanceCriteria, by: person)
        let tests = fixture.directory.appending(path: Fixture.testFile)
        let testFolder = tests.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: testFolder, withIntermediateDirectories: true)
        try "import Testing\n@Test func usesSelectedUnits() {}\n".write(to: tests, atomically: true, encoding: .utf8)
        let events: [EventKind] = [
            .nodeCreated(spec: spec, ticket: ticket.key), .gateOpened(.build),
            .testsFixed(digest: Hashing.digest(of: testFolder)), .phaseChanged(to: .ready),
            .changeSubmitted(run: "fixture-builder", commit: "candidate"), .phaseChanged(to: .checking),
        ]
        try await ledger.append(events.map { LedgerEvent(node: spec.id, by: person, kind: $0) })

        let workspace = VerificationWorkspace(fixture: fixture)
        var team = AgentTeam(name: "Fixture", decomposer: workspace, testAuthor: workspace, implementer: workspace)
        team.reviewer = reviewer
        var policy = AgentOSCore.Policy()
        policy.pipeline = .singleOwner
        let reconciler = Reconciler(ledger: ledger, tracker: LocalTrackerAdapter(tracker: tracker),
            external: NoExternalSystem(), workspace: workspace,
            artifacts: FileArtifactStore(directory: fixture.root.appending(path: "artifacts")),
            checks: workspace, team: team, policy: policy)
        return try await withHangGuard("verification records its result") {
            while !Task.isCancelled {
                let round = await reconciler.runRound(waitForAgents: true)
                try #require(round.safeStop == nil, "\(round.safeStop ?? "")")
                let records = await ledger.records(for: spec.id)
                let verificationRuns = Self.verificationRuns(in: records)
                if round.isIdle || records.contains(where: {
                    guard case .runFinished(let run, _) = $0.event.kind else { return false }
                    return verificationRuns.contains(run)
                }) { return records }
            }
            throw CancellationError()
        }
    }

    static func verificationRuns(in records: [RecordedEvent]) -> Set<RunID> {
        Set(records.compactMap {
            guard case .runStarted(let run, .verifier) = $0.event.kind else { return nil }
            return run
        })
    }

    struct VerificationWorkspace: Workspace, CheckRunner, Decomposer, TestAuthor, Implementer {
        let fixture: Fixture
        let testArea = "Tests/"
        let agentContext = ""

        func prepare() async throws {}
        func branch(for id: NodeID) -> String { "agentos/leaf/\(id)" }
        func worktree(for id: NodeID) -> URL { fixture.directory }
        func testFolder(for spec: NodeSpec) -> String { "Tests/UnitsTests" }
        func head(of directory: URL) async throws -> String { "candidate" }
        func changedFiles(in directory: URL) async throws -> [String] { ["Sources/Display/Units.swift"] }
        func reviewContext(in directory: URL, against branch: String) async throws -> ReviewContext {
            fixture.review(.verificationReview).context
        }
        func existingComponents() -> [String] { ["Display"] }
        func prepareBuild(in directory: URL) async throws {}
        func runChecks(in directory: URL, only testTarget: String?) async -> CheckOutput {
            CheckOutput(passed: true, summary: "Passed", log: "Test run with 1 test passed")
        }
        func whyLandingMustWait(for id: NodeID) async throws -> String? { "Fixture stops before landing." }

        func createWorktree(for id: NodeID) async throws -> URL { throw unexpectedStep }
        func removeWorktree(for id: NodeID) async throws { throw unexpectedStep }
        func commitAll(in directory: URL, message: String, author: String) async throws -> String? { throw unexpectedStep }
        func rebaseOntoMain(_ directory: URL) async throws -> RebaseResult { .clean }
        func abortRebase(_ directory: URL) async throws { throw unexpectedStep }
        func resetForRework(_ directory: URL) async throws { throw unexpectedStep }
        func landOnMain(_ id: NodeID) async throws -> String { throw unexpectedStep }
        func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown { throw unexpectedStep }
        func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport { throw unexpectedStep }
        func implement(_ task: AgentTask) async throws -> AgentReport { throw unexpectedStep }

        private var unexpectedStep: AgentFailure { AgentFailure("The fixture starts with a submitted change to verify.") }
    }

    enum Job: String, CaseIterable, Sendable {
        case decomposer, testAuthor, implementer, owner, acceptanceReview, changeReview, verificationReview, diagnoser

        var guardRole: AgentRole {
            switch self {
            case .decomposer: .decomposer
            case .testAuthor: .testAuthor
            case .implementer: .implementer
            case .owner: .owner
            case .acceptanceReview, .changeReview, .verificationReview: .verifier
            case .diagnoser: .diagnoser
            }
        }

        var writesReport: Bool { self == .testAuthor || self == .implementer || self == .owner }
    }

    enum RoleResult: Sendable {
        case breakdown(Breakdown), report(AgentReport), review(ReviewResult), diagnosis(Diagnosis)
    }

    actor ScriptedRuntime: AgentRuntime {
        struct Call: Sendable {
            let request: AgentRuntimeRequest
            let copiedLog: (url: URL, contents: String)?
        }

        private(set) var calls: [Call] = []
        let result: AgentRuntimeResult
        let report: AgentReport?
        let observesDiagnosisLogs: Bool

        init(result: AgentRuntimeResult, report: AgentReport?, observesDiagnosisLogs: Bool) {
            self.result = result
            self.report = report
            self.observesDiagnosisLogs = observesDiagnosisLogs
        }

        func run(_ request: AgentRuntimeRequest) async throws -> AgentRuntimeResult {
            var copiedLog: (URL, String)?
            if observesDiagnosisLogs {
                let readableFiles = try request.extraReadableDirectories.flatMap {
                    try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
                }
                if readableFiles.count == 1, let copy = readableFiles.first {
                    copiedLog = (copy, try String(contentsOf: copy, encoding: .utf8))
                }
            }
            calls.append(Call(request: request, copiedLog: copiedLog))
            if let report {
                try JSONEncoder().encode(report).write(to: request.workingDirectory.appending(path: ".agentos-report.json"))
            }
            return result
        }
    }

    struct Fixture: Sendable {
        static let testFile = "Tests/UnitsTests/UnitsTests.swift"
        static let diagnosisHistory = "A fixture agent reported a mismatch in the displayed units."
        let root: URL
        var directory: URL { root.appending(path: "worktree", directoryHint: .isDirectory) }
        var extras: URL { root.appending(path: "references", directoryHint: .isDirectory) }
        var historyLog: URL { root.appending(path: "prior-run.log") }
        var liveLog: URL { root.appending(path: "live.log") }
        let spec = NodeSpec(id: "wn-UNITS-1", kind: .leaf, title: "Use selected units in the total",
                            intent: "Keep display and preference in sync", acceptanceCriteria: ["Total uses selected units."],
                            touches: ["Display"], predictedPaths: ["Sources/Display/"])

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: "GH-228-\(UUID().uuidString)")
            do {
                for folder in [directory, extras] {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                }
                try Self.diagnosisHistory.write(to: historyLog, atomically: true, encoding: .utf8)
            } catch {
                remove()
                throw error
            }
        }

        func remove() {
            guard FileManager.default.fileExists(atPath: root.path) else { return }
            do { try FileManager.default.removeItem(at: root) }
            catch { Issue.record("Could not remove the runtime test fixture: \(error)") }
        }

        func configuration(for job: Job) -> AgentRuntimeConfiguration {
            let roleDenials: [String] = switch job.guardRole {
            case .verifier: ["write", "git"]
            case .diagnoser: ["write", "shell"]
            default: []
            }
            return AgentRuntimeConfiguration(model: "planned-\(job.rawValue)", effort: .high,
                fallbackModels: ["alternate-\(job.rawValue)", nil], fallbackEfforts: [.medium, nil],
                extraReadableDirectories: job == .diagnoser ? [] : [extras],
                deniedTools: ["network installs"] + roleDenials, protectedPaths: ["Protected/"],
                guardMode: .enforce, timeout: job == .diagnoser ? .seconds(312) : .seconds(731))
        }

        func task(for job: Job) -> AgentTask {
            AgentTask(spec: spec, run: "task-\(job.rawValue)", directory: directory, testFolder: "Tests/UnitsTests",
                      scratchDirectory: directory.appending(path: "scratch"), context: "Keep the formatter pure.",
                      previousFailure: "Zero totals used the wrong unit.", log: liveLog,
                      expectedAPI: ["Totals.formatted(unit:)"], testArea: "Tests/",
                      recordedTestFiles: [Self.testFile], testsLocked: job != .testAuthor)
        }

        var breakdown: BreakdownRequest {
            BreakdownRequest(spec: spec, existingComponents: ["Display", "Preferences"], log: liveLog, codebase: directory)
        }

        func review(_ job: Job) -> ReviewRequest {
            ReviewRequest(stage: job == .acceptanceReview ? .acceptanceTests : .change,
                spec: spec, acceptanceTests: [Self.testFile: "test selected units"],
                context: ReviewContext(baseBranch: "agentos/UNITS", commit: "candidate",
                    fullDiff: "+ total.formatted(unit: selected)", changedFiles: ["Sources/Display/Units.swift"],
                    recentChanges: [], uiEvidence: nil),
                directory: directory, testFolder: "Tests/UnitsTests", log: liveLog, testFiles: [Self.testFile],
                checkResults: job == .verificationReview
                    ? [CheckResult(name: "own acceptance tests on branch", passed: true, summary: "The units suite passed.")]
                    : [])
        }

        var diagnosis: DiagnosisRequest {
            DiagnosisRequest(ticketKey: "UNITS-1", title: spec.title, acceptanceCriteria: spec.acceptanceCriteria,
                escalation: "The retry limit was reached.", history: ["The verifier found the old units."],
                logs: [historyLog], directory: directory, log: liveLog)
        }

        func existingPrompt(for job: Job, diagnosisLogs: [URL]) -> String {
            switch job {
            case .decomposer: CopilotDecomposer.prompt(for: breakdown)
            case .testAuthor: CopilotTestAuthor.prompt(for: task(for: job))
            case .implementer: CopilotImplementer.prompt(for: task(for: job))
            case .owner: CopilotOwner.prompt(for: task(for: job))
            case .acceptanceReview, .changeReview, .verificationReview: CopilotReviewer.prompt(for: review(job))
            case .diagnoser: CopilotDiagnoser.prompt(for: diagnosis, logs: diagnosisLogs)
            }
        }

        func report(for job: Job) -> AgentReport {
            switch job {
            case .testAuthor: AgentReport(assumptions: ["Reuse the total fixture."], expectedAPI: ["Totals.format(unit:)"])
            case .implementer: AgentReport(brokenTest: BrokenTestReport(
                testName: "UnitsTests.selectedUnit", reason: "The fixture ignores the selected unit."))
            case .owner: AgentReport(questions: [AgentQuestion(
                question: "Which unit should be the default?", suggestion: "Use the saved preference.")])
            default: AgentReport()
            }
        }

        func findings(for job: Job) -> [String] {
            switch job {
            case .acceptanceReview: ["The tests omit the zero-total case."]
            case .changeReview: ["The change ignores the saved preference."]
            default: []
            }
        }

        func usage(for job: Job) -> RunUsage {
            job == .verificationReview
                ? RunUsage(costs: [.usd: 0.125], inputTokens: 125, outputTokens: 25)
                : RunUsage(costs: [.usd: 0.25], inputTokens: 350, outputTokens: 65)
        }

        func actualSettings(for job: Job) -> AgentRunSettings {
            AgentRunSettings(model: "alternate-\(job.rawValue)", effort: ReasoningEffort.medium.rawValue)
        }

        func runtime(for job: Job, outcome: AgentRuntimeOutcome = .finished) -> ScriptedRuntime {
            let output: String
            switch job {
            case .decomposer:
                output = """
                    {"children":[{"title":"Show the chosen units","acceptanceCriteria":["The total uses the selected units."],
                    "predictedPaths":["Sources/Display/Units.swift"]}],"assumptions":["Reuse the total formatter."]}
                    """
            case .acceptanceReview, .changeReview, .verificationReview:
                let findings = findings(for: job).map { "\"\($0)\"" }.joined(separator: ",")
                output = """
                    {"passed":\(job == .verificationReview),"findings":[\(findings)],
                    "followUps":["Check the display contrast separately."]}
                    """
            case .diagnoser:
                output = """
                    {"cause":"The formatter selected the wrong units.",
                    "nextStep":"Clarify the desired units and add harness:retry."}
                    """
            case .testAuthor, .implementer, .owner:
                output = "Run complete. The report is in the working directory."
            }
            return ScriptedRuntime(result: AgentRuntimeResult(outcome: outcome, output: output, usage: usage(for: job),
                    model: actualSettings(for: job).model, effort: .medium, runtimeName: "fixture-runtime", runtimeVersion: "7.4"),
                report: job.writesReport ? report(for: job) : nil,
                observesDiagnosisLogs: job == .diagnoser)
        }

        func run(_ job: Job, on runtime: any AgentRuntime) async throws -> RoleResult {
            let config = configuration(for: job)
            switch job {
            case .decomposer:
                return .breakdown(try await RuntimeDecomposer(runtime: runtime, configuration: config)
                    .proposeChildren(breakdown))
            case .testAuthor:
                return .report(try await RuntimeTestAuthor(runtime: runtime, configuration: config)
                    .writeAcceptanceTests(task(for: job)))
            case .implementer:
                return .report(try await RuntimeImplementer(runtime: runtime, configuration: config)
                    .implement(task(for: job)))
            case .owner:
                return .report(try await RuntimeOwner(runtime: runtime, configuration: config).own(task(for: job)))
            case .acceptanceReview, .changeReview, .verificationReview:
                return .review(try await RuntimeReviewer(runtime: runtime, configuration: config).review(review(job)))
            case .diagnoser:
                return .diagnosis(try await RuntimeDiagnoser(runtime: runtime, configuration: config).diagnose(diagnosis))
            }
        }
    }
}
