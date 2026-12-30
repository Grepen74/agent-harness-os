import Foundation

extension Reconciler {
    /// Fast feedback on the leaf's own branch: only its own acceptance tests (doc 08 §4, layer 2).
    func preCheck(_ node: NodeState) async throws -> String {
        guard let submission = node.lastSubmission else { return "\(node.displayName): nothing submitted" }
        let run = Self.newRunID()
        let directory = workspace.worktree(for: node.id)
        let suite = node.recordedTests?.suite ?? node.spec.testTarget
        try await write(node.id, by: .reconciler, [.runStarted(run: run, role: .verifier)], expecting: node.version)

        var output: CheckOutput
        var commit = submission.commit
        if let tampered = try await protectedTestsViolation(node, in: directory) {
            output = CheckOutput(passed: false, summary: tampered, log: tampered)
        } else {
            try await workspace.prepareBuild(in: directory)
            commit = try await workspace.head(of: directory)
            let check = CheckRun(node: node, run: run, log: agentLog(node, run))
            output = try await runClaimedCheck(.leafCheck, check, commit: commit, in: directory, only: suite)
            if case .runnerCrash = output.failureKind {
                AgentLog.append("The test runner crashed; checking again.", to: check.log)
                output = try await runClaimedCheck(.leafCheck, check, commit: commit, in: directory, only: suite)
            }
            if Self.ranNoTests(output) {
                output = CheckOutput(
                    passed: false, summary: "no tests matched suite \(suite)", log: output.log,
                    failingTargets: output.failingTargets, checks: output.checks
                )
            }
        }
        if case .runnerCrash = output.failureKind {
            return try await recordRepeatedRunnerCrash(
                node,
                output: output,
                check: "own acceptance tests on branch",
                builtBy: submission.run,
                checkedBy: run,
                commit: commit
            )
        }
        try Task.checkCancellation()
        let evidence = try makeEvidence(node, check: "own acceptance tests on branch", output: output,
                                        builtBy: submission.run, checkedBy: run, commit: commit,
                                        failureClassification: output.passed ? nil : .ownMistake)
        let verifier = Participant.agent(run: run, role: .verifier)
        var kinds: [EventKind] = [.evidenceRecorded(evidence)]
        let workflow = await effectivePolicy(for: node.id)
        if output.passed, pipeline(for: node, using: workflow) == .singleOwner {
            let context = try await workspace.reviewContext(in: directory, against: requirementBranch(for: node.id))
            try await write(node.id, by: verifier, kinds)
            kinds = []
            let results = evidence.checks
                ?? [CheckResult(name: evidence.check, passed: evidence.passed, summary: evidence.summary)]
            let result = try await review(node, stage: .change, context: context, in: directory, run: run,
                                          checkResults: results)
            if !result.passed {
                return try await returnReviewFindings(result, stage: .change, node: node, run: run)
            }
            if workflow.guesswork == .assumeAndReport, let assumptions = node.assumptions[.owner], !assumptions.isEmpty {
                let reason = "Review the owner's tests, change and assumptions, then add \(HarnessCommand.build.label) to approve them."
                try await write(node.id, by: verifier, [
                    .runFinished(run: run, outcome: "waiting for assumption approval"),
                    .flagSet(.needsInput, reason: reason),
                ])
                await tracker.comment(on: node.ticket, "\(Self.needsInputMarker): \(reason)"
                    + Self.assumptionsNote("Assumptions this work rests on", assumptions))
                return "\(node.displayName) change review passed → Needs input"
            }
        }
        try await write(node.id, by: verifier, kinds + [
            .runFinished(run: run, outcome: output.passed ? "passed" : "failed"),
            .phaseChanged(to: output.passed ? .landing : .ready)])
        if output.passed { return "\(node.displayName) pre-checked by \(run) → Landing queue" }
        await tracker.comment(on: node.ticket, "🔁 Pre-check failed; this is the agent's own mistake: \(output.summary)")
        return try await escalateIfNeeded(node.id) ?? "\(node.displayName) failed pre-check; will retry"
    }

    // MARK: Helpers

    func recordRepeatedRunnerCrash(
        _ node: NodeState,
        output: CheckOutput,
        check: String,
        builtBy: RunID,
        checkedBy: RunID,
        commit: String
    ) async throws -> String {
        let evidence = try makeEvidence(
            node,
            check: check,
            output: output,
            builtBy: builtBy,
            checkedBy: checkedBy,
            commit: commit,
            failureClassification: .runnerCrash
        )
        let reason = "Runner crash repeated after one retry: \(output.summary)"
        try await write(node.id, by: .agent(run: checkedBy, role: .verifier), [
            .evidenceRecorded(evidence),
            .runFinished(run: checkedBy, outcome: "runner crash"),
            .flagSet(.escalated, reason: reason),
        ])
        let tail = output.log.split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(60)
            .joined(separator: "\n")
        await tracker.comment(on: node.ticket, """
            ⚠️ Needs a human: \(reason)
            Full stored log: \(evidence.artifactPath)

            <details>
            <summary>Last 60 runner log lines</summary>

            \(tail)
            </details>

            When the runner is available, add harness:retry.
            """)
        return "\(node.displayName) runner crash repeated → needs human"
    }

    /// Moves a leaf onto the latest landing branch, renewing only previously intact test locks.
    func rebaseOntoMain(_ node: NodeState, in directory: URL) async throws -> RebaseResult {
        try await renewingTestsLocks(node, in: directory) { try await workspace.rebaseOntoMain(directory) }
    }

    /// Starts the implementation over from the leaf's tests on the latest landing branch, moving the lock as above.
    func resetForRework(_ node: NodeState, in directory: URL) async throws {
        try await renewingTestsLocks(node, in: directory) { try await workspace.resetForRework(directory) }
    }

    private func renewingTestsLocks<T>(_ node: NodeState, in directory: URL,
                                      _ move: () async throws -> T) async throws -> T {
        let current = await ledger.workingState().nodes[node.id] ?? node
        // The move throws uncommitted changes away first, so they don't count.
        try await workspace.discardChanges(keeping: [], in: directory)
        let folder = workspace.testFolder(for: current.spec)
        let intact = current.testsLocksIntact(in: directory, testFolder: folder)
        let result = try await move()
        let renewals = current.renewedTestsLocks(in: directory, testFolder: folder, wasIntact: intact)
        if !renewals.isEmpty {
            try await write(node.id, by: .reconciler, renewals)
        }
        return result
    }

    func testsDigest(_ node: NodeState, in directory: URL) -> String {
        node.acceptanceTestsDigest(in: directory, testFolder: workspace.testFolder(for: node.spec))
    }

    /// Acceptance tests are locked: the node's own must match their fingerprint, and the branch may not touch
    /// any other node's tests (the implementer must never "fix" a conflict by editing someone else's tests),
    /// nor any protected path (e.g. the agents' own instructions). The only exception: other work's tests the
    /// test author updated with the acceptance tests, locked by their own fingerprint.
    func protectedTestsViolation(_ node: NodeState, in directory: URL,
                                 changedFiles: [String]? = nil) async throws -> String? {
        if testsDigest(node, in: directory) != node.testsDigest {
            return "Acceptance tests were changed after they were fixed (not allowed)"
        }
        if !node.updatedOtherTests.isEmpty,
           Hashing.digest(ofFiles: node.updatedOtherTests, in: directory) != node.updatedOtherTestsDigest {
            return "Other work's tests the acceptance tests updated were changed afterwards (not allowed): "
                + node.updatedOtherTests.joined(separator: ", ")
        }
        let changed: [String]
        if let changedFiles { changed = changedFiles }
        else { changed = try await workspace.changedFiles(in: directory) }
        let testScope = TestWriteScope(node: node, testFolder: workspace.testFolder(for: node.spec),
                                       areas: workspace.updatableTestAreas, protectedPaths: policy.protectedPaths)
        if changed.contains(where: { testScope.restriction(for: $0, preservingFingerprints: true) == .acceptanceTests }) {
            return "Acceptance tests were changed after they were fixed (not allowed)"
        }
        let others = changed.filter { testScope.restriction(for: $0, preservingFingerprints: true) == .otherTests }
        if !others.isEmpty { return "Changed other nodes' tests (not allowed): \(others.joined(separator: ", "))" }
        let protected = policy.protectedPathViolations(changed)
        return protected.isEmpty ? nil : "Changed protected files (not allowed): \(protected.joined(separator: ", "))"
    }

    func makeEvidence(_ node: NodeState, check: String, output: CheckOutput, builtBy: RunID, checkedBy: RunID,
                              commit: String, failureClassification: FailureClassification? = nil) throws -> Evidence {
        let artifact = try artifacts.put(named: "\(node.id)-\(checkedBy).log", contents: Data(output.log.utf8))
        return Evidence(check: check, passed: output.passed, summary: output.summary, specHash: node.spec.specHash,
                        builtBy: builtBy, checkedBy: checkedBy, artifactPath: artifact.path, artifactSHA256: artifact.sha256,
                        commit: commit, failureClassification: failureClassification,
                        details: output.failingTests.isEmpty ? nil : output.failingTests.sorted().joined(separator: "\n"),
                        checks: output.checks.isEmpty ? nil : output.checks)
    }
}

public extension NodeState {
    /// Whether other work's tests this node's acceptance tests updated are as they were locked.
    func updatedOtherTestsIntact(in directory: URL) -> Bool {
        updatedOtherTests.isEmpty || Hashing.digest(ofFiles: updatedOtherTests, in: directory) == updatedOtherTestsDigest
    }

    /// After the harness moved the leaf onto a newer landing branch: the new lock when that changed those tests,
    /// and only when they were intact before, so nothing an agent changed is ever accepted.
    func renewedOtherTestsLock(in directory: URL, wasIntact: Bool) -> EventKind? {
        guard wasIntact, !updatedOtherTests.isEmpty else { return nil }
        let digest = Hashing.digest(ofFiles: updatedOtherTests, in: directory)
        return digest == updatedOtherTestsDigest ? nil : .otherTestsUpdated(files: updatedOtherTests, digest: digest)
    }
}
