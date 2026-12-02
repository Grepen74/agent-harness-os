// Expected API: RepositorySnapshot.copilotVersion supplies the detected version to
// ReadinessRules. CopilotCLI.preToolUseLaunchArguments optionally substitutes the
// extra arguments used to attach an active hook to the child process. The fallback
// reason reaches the activity log through Reconciler.runRound's RoundReport.actions.
// Reviewer-only criterion 5: real-repo-mode.md documents guard architecture and
// rules, agents.guard and tighten-only overrides, ledger events, after-run
// verification as a safety net, and behavior without hook support.
@testable import AgentOSAdapters
import AgentOSCore
import AgentOSTestSupport
import Foundation
import Testing

@Suite
struct GH_203Tests {
    @Test
    func anOlderCopilotRunsUnguardedAndCanSubmitPassingWork() async throws {
        let run = try await Self.run(.source, version: Self.olderVersion)
        let supported = try await Self.run(.source, version: Self.newerVersion)

        #expect(run.hook == "absent", "The older CLI was launched without a preToolUse attachment.")
        #expect(run.evidence.passed, "The implementer can submit an ordinary change and it still passes verification.")
        #expect(supported.hook == "attached", "The same launch enables the guard when the CLI supports it.")
        #expect(supported.evidence.passed)
    }

    @Test
    func readinessWarnsThatRunsAreUnguardedAndRecommendsUpdatingCopilot() throws {
        var repo = Self.readySnapshot()
        let baseline = Baseline(commit: repo.commit, passed: true, summary: "Passed", seconds: 0, log: nil)
        repo.copilotVersion = Self.newerVersion
        let supported = ReadinessRules.findings(for: repo, baseline: baseline)
        try #require(ReadinessScan(branch: repo.branch, commit: repo.commit, findings: supported).isReady)
        #expect(!supported.contains { Self.describesMissingHookSupport(Self.text(of: $0)) })

        repo.copilotVersion = Self.olderVersion
        let findings = ReadinessRules.findings(for: repo, baseline: baseline)
        let warning = try #require(findings.first { Self.describesMissingHookSupport(Self.text(of: $0)) })
        let text = Self.text(of: warning)
        #expect(warning.severity == .warning)
        #expect(ReadinessScan(branch: repo.branch, commit: repo.commit, findings: findings).isReady)
        #expect(text.contains("unguarded") || text.contains("without the guard")
            || text.contains("without a guard") || text.contains("guard is off"))
        #expect(text.contains("update") || text.contains("upgrade"))
    }

    @Test
    func activityLogExplainsWhyTheGuardIsOffForTheOlderCopilot() async throws {
        let run = try await Self.run(.source, version: Self.olderVersion)

        #expect(run.actions.contains { action in
            let text = action.lowercased()
            return text.contains("guard")
                && (text.contains("off") || text.contains("disabled") || text.contains("unguarded"))
                && Self.describesMissingHookSupport(text)
        }, "The Activity pane needs an action that says the guard is off and explains the missing hook support.")
    }

    @Test(arguments: [EditedFile.lockedTest, .otherNodesTest, .protectedPath])
    func guardedRunsStillRejectMissedEditsJustAsUnguardedRunsDo(file: EditedFile) async throws {
        let unguarded = try await Self.run(file, version: Self.olderVersion)
        let guarded = try await Self.run(file, version: Self.newerVersion)

        #expect(unguarded.hook == "absent")
        #expect(guarded.hook == "attached", "Exercise a run launched with a guard, not two unguarded runs.")
        #expect(!unguarded.evidence.passed)
        #expect(!guarded.evidence.passed)
        #expect(unguarded.evidence.summary == file.rejection)
        #expect(guarded.evidence.summary == unguarded.evidence.summary)
    }

    private static let olderVersion = "0.0.1"
    private static let newerVersion = "999.0.0"

    private static func text(of finding: Finding) -> String {
        [finding.title, finding.detail, finding.suggestion ?? ""].joined(separator: " ").lowercased()
    }

    private static func describesMissingHookSupport(_ text: String) -> Bool {
        text.contains("hook") && (text.contains("doesn't support") || text.contains("does not support")
            || text.contains("unsupported") || text.contains("not supported") || text.contains("lacks")
            || text.contains("no hook support") || text.contains("without hook support"))
    }

    private static func readySnapshot() -> RepositorySnapshot {
        let contents = [
            "README.md": "# Fixture",
            "AGENTS.md": "Build with `swift build`, test with `swift test`.",
            "CONTRIBUTING.md": "## Definition of Done\nTests pass.",
            ".github/CODEOWNERS": "* @team",
            ".agentos/config.json": """
                {"test":{"command":"swift test","only":"--filter {suiteRegex}"},
                 "leafTests":{"target":"DemoTests","folder":"Tests/DemoTests"}}
                """,
            "Package.swift": #"targets: [.testTarget(name: "DemoTests")]"#,
        ]
        var repo = RepositorySnapshot(
            branch: "main", commit: "abc1234567", files: Array(contents.keys), contents: contents
        )
        repo.swiftTestingFiles = 1
        return repo
    }

    private static func run(_ file: EditedFile, version: String) async throws -> Result {
        let fixture = try Fixture(file: file, version: version)
        defer { fixture.removeFiles() }
        return try await withHangGuard("GH-203 implementation and verification") { try await fixture.run() }
    }

    enum EditedFile: Sendable {
        case source, lockedTest, otherNodesTest, protectedPath

        var path: String {
            switch self {
            case .source: "Sources/Fix.swift"
            case .lockedTest: "Tests/DemoTests/WORK_1Tests/WORK_1Tests.swift"
            case .otherNodesTest: "Tests/DemoTests/WORK_2Tests/WORK_2Tests.swift"
            case .protectedPath: "AGENTS.md"
            }
        }

        var rejection: String? {
            switch self {
            case .source: nil
            case .lockedTest: "Acceptance tests were changed after they were fixed (not allowed)"
            case .otherNodesTest: "Changed other nodes' tests (not allowed): \(path)"
            case .protectedPath: "Changed protected files (not allowed): \(path)"
            }
        }
    }

    private struct Result: Sendable {
        let hook: String
        let actions: [String]
        let evidence: Evidence
    }

    private struct Fixture: Sendable {
        private static let hookOption = "--fixture-attached-pre-tool-use"
        private static let ticket = "WORK-1"
        private static let nodeID = "wn-WORK-1"
        private static let original = "original fixture contents\n"
        private static let modified = "changed by fixture Copilot\n"

        let root: URL
        let worktree: URL
        let executable: URL
        let edit: EditedFile
        let version: String

        init(file: EditedFile, version: String) throws {
            let temp = ProcessInfo.processInfo.environment["TMPDIR"]
                .map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
            root = temp.appending(path: "GH-203-\(UUID().uuidString)")
            worktree = root.appending(path: "leaf")
            executable = root.appending(path: "copilot")
            edit = file
            self.version = version
            do {
                for tracked in [EditedFile.source, .lockedTest, .otherNodesTest, .protectedPath] {
                    let url = worktree.appending(path: tracked.path)
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    try Self.original.write(to: url, atomically: true, encoding: .utf8)
                }
                // The fake CLI can observe hook attachment but deliberately makes its
                // fixture edit without emitting a tool call.
                try """
                    #!/bin/sh
                    set -eu
                    if [ "${1:-}" = "--version" ]; then
                        printf '%s\\n' '\(version)'
                        exit 0
                    fi
                    hook=absent
                    for option; do
                        if [ "$option" = '\(Self.hookOption)' ]; then hook=attached; fi
                    done
                    printf '%s\\n' "$hook" > invocation.txt
                    printf '%s\\n' '\(Self.modified.dropLast())' > '\(edit.path)'
                    """.write(to: executable, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            } catch {
                removeFiles()
                throw error
            }
        }

        func removeFiles() {
            do {
                if FileManager.default.fileExists(atPath: root.path) {
                    try FileManager.default.removeItem(at: root)
                }
            } catch {
                Issue.record("Couldn't remove the GH-203 fixture: \(error)")
            }
        }

        func run() async throws -> Result {
            let ledger = try Ledger()
            let tracker = LocalTracker(store: nil)
            let workspace = FixtureWorkspace(directory: worktree)
            let protectedPaths = [EditedFile.protectedPath.path]
            var cli = CopilotCLI(executable: executable.path, protectedPaths: protectedPaths)
            cli.cliSettings = root.appending(path: "settings.json")
            cli.preToolUseLaunchArguments = { _ in [Self.hookOption] }
            let detectedVersion = CopilotRuntimeVersion.read(executable: executable.path, in: worktree)
            try #require(detectedVersion == version, "The fake executable must report the version being tested.")
            let reconciler = Reconciler(
                ledger: ledger, tracker: tracker.adapter, external: NoExternalSystem(), workspace: workspace,
                artifacts: FileArtifactStore(directory: root.appending(path: "logs")), checks: PassingChecks(),
                team: .copilot(cli), policy: Policy(protectedPaths: protectedPaths),
                agentRuntimeName: "copilot", agentRuntimeVersion: detectedVersion
            )
            let spec = NodeSpec(id: Self.nodeID, parent: nil, kind: .leaf, title: "Verify a submitted change",
                                intent: "Keep after-run safeguards", acceptanceCriteria: ["Verify the change"])
            let file = EditedFile.lockedTest.path
            try await ledger.append([
                LedgerEvent(node: spec.id, by: .human("Reviewer"), kind: .nodeCreated(spec: spec, ticket: Self.ticket)),
                LedgerEvent(node: spec.id, by: .reconciler, kind: .testsRecorded(files: [file], suite: spec.testTarget)),
                LedgerEvent(node: spec.id, by: .reconciler,
                            kind: .testsFixed(digest: Hashing.digest(ofRecordedFiles: [file], in: worktree))),
                LedgerEvent(node: spec.id, by: .reconciler, kind: .phaseChanged(to: .ready)),
                LedgerEvent(node: spec.id, by: .human("Reviewer"), kind: .gateOpened(.build)),
            ])

            var actions: [String] = []
            var evidence: Evidence?
            try await eventually("an independent verifier records evidence for the fake Copilot submission") {
                let report = await reconciler.runRound(waitForAgents: true)
                try #require(report.safeStop == nil, "\(report.safeStop ?? "")")
                actions += report.actions
                evidence = await ledger.workingState().nodes[spec.id]?.evidence.first
                try #require(!report.isIdle || evidence != nil, "The harness stopped advancing before verification.")
                return evidence != nil
            }

            #expect(try String(contentsOf: worktree.appending(path: edit.path), encoding: .utf8) == Self.modified)
            let hook = try String(contentsOf: worktree.appending(path: "invocation.txt"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return Result(hook: hook, actions: actions, evidence: try #require(evidence))
        }

        private struct FixtureWorkspace: Workspace {
            let directory: URL
            let testArea = "Tests/DemoTests/"
            let agentContext = ""

            func prepare() {}
            func branch(for id: NodeID) -> String { "fixture/\(id)" }
            func worktree(for id: NodeID) -> URL { directory }
            func createWorktree(for id: NodeID) -> URL { directory }
            func removeWorktree(for id: NodeID) throws { throw AgentFailure("Unexpected worktree removal") }
            func commitAll(in directory: URL, message: String, author: String) throws -> String? {
                try changedFiles(in: directory).isEmpty ? nil : "fixture-submission"
            }
            func head(of directory: URL) -> String { "fixture-submission" }
            func changedFiles(in directory: URL) throws -> [String] {
                try [EditedFile.source, .lockedTest, .otherNodesTest, .protectedPath].map(\.path).filter {
                    try String(contentsOf: directory.appending(path: $0), encoding: .utf8) != Fixture.original
                }
            }
            func testFolder(for spec: NodeSpec) -> String { testArea + spec.testTarget }
            func rebaseOntoMain(_ directory: URL) -> RebaseResult { .clean }
            func abortRebase(_ directory: URL) throws { throw AgentFailure("Unexpected rebase abort") }
            func resetForRework(_ directory: URL) throws { throw AgentFailure("Unexpected rework") }
            func landOnMain(_ id: NodeID) throws -> String { throw AgentFailure("Unexpected landing") }
            func whyLandingMustWait(for id: NodeID) -> String? { "Landing is outside this scenario" }
            func existingComponents() -> [String] { [] }
            func prepareBuild(in directory: URL) {}
        }

        private struct PassingChecks: CheckRunner {
            func runChecks(in directory: URL, only testTarget: String?) -> CheckOutput {
                CheckOutput(passed: true, summary: "Passed fixture checks", log: "Passed fixture checks")
            }
        }
    }
}
