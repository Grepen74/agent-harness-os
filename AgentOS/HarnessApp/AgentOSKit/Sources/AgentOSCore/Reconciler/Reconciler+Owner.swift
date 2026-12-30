import Foundation

extension NodeState {
    var awaitingOwnerAssumptionApproval: Bool {
        phase == .checking && flags[.needsInput] != nil && openQuestions.isEmpty
            && !(assumptions[.owner] ?? []).isEmpty
    }
}

extension Reconciler {
    func buildAsOwner(_ node: NodeState) async throws -> String {
        let workflow = await effectivePolicy(for: node.id)
        guard let owner = team.owner else {
            let reason = "The single-owner pipeline has no owner agent. Assign an owner or select relay, then add harness:retry."
            try await write(node.id, by: .reconciler, [.flagSet(.escalated, reason: reason)], expecting: node.version)
            await tracker.comment(on: node.ticket, reason)
            return "\(node.displayName) has no owner agent"
        }
        guard leafReviewer(singleOwner: true) != nil else {
            let reason = "The single-owner pipeline has no independent reviewer. Assign a reviewer or select relay, then add harness:retry."
            try await write(node.id, by: .reconciler, [.flagSet(.escalated, reason: reason)], expecting: node.version)
            await tracker.comment(on: node.ticket, reason)
            return "\(node.displayName) has no independent reviewer"
        }

        let run = Self.newRunID()
        let author = Participant.agent(run: run, role: .owner)
        let layout: [EventKind] = node.needsLeafTestLayoutChoice ? [.leafTestLayoutChosen(layout: workflow.leafTestLayout)] : []
        if let runBudget { try await ledger.checkRunBudget(runBudget) }
        let directory: URL
        let startingCommit: String?
        let phase: [EventKind] = [.phaseChanged(to: .building)]
        let reusesCheckout = node.testsDigest != nil || node.recordedTests != nil
        do {
            directory = reusesCheckout ? workspace.worktree(for: node.id) : try await workspace.createWorktree(for: node.id)
            startingCommit = try await workspace.agentCheckoutHead(in: directory)
        } catch {
            try await startFailedAgentSetup(run, .owner, node: node, before: layout, after: phase)
            throw error
        }
        let job = try await startAgentJob(run, .owner, node: node, startingCommit: startingCommit, before: layout, after: phase)
        let current = await ledger.workingState().nodes[node.id] ?? node
        let locked = current.testsDigest != nil
        let folder = workspace.testFolder(for: node.spec)
        let feature = current.leafTestLayout == .feature
        let testArea = workspace.testArea.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if reusesCheckout {
            try await workspace.discardChanges(keeping: [], in: directory)
        }
        let existingTests = feature && !locked ? Set(try committedTestFiles(in: directory, folder: testArea)) : []
        try await workspace.prepareBuild(in: directory)
        let task = await makeTask(current, run: run, in: directory, log: agentLog(node, run), for: .owner)
        let report = try await withScratchDirectory(task.scratchDirectory) {
            try await watchingUserGitState(node, run: run) {
                try await invokeAgent(job, node: node.id, in: task.directory, log: task.log) { try await owner.own(task) }
            }
        }
        try Task.checkCancellation()

        var questions = workflow.questions(in: report, role: .owner)
        if let scope = report.scopeRequest {
            let paths = scope.paths.isEmpty ? "code" : scope.paths.joined(separator: ", ")
            questions = report.questions.filter { !questions.contains($0) } + questions
                + [AgentQuestion(question: "May the owner change \(paths), outside what this work item touches "
                    + "(\(task.spec.touches.joined(separator: ", ")))? \(scope.reason)")]
        }
        if !questions.isEmpty {
            try await workspace.discardChanges(keeping: [], in: directory)
            return try await raise(questions, on: node, by: author, run: run, role: .owner,
                                   additionalKinds: [.phaseChanged(to: locked ? .ready : .specified)])
        }
        if let problem = report.brokenTest {
            try await workspace.discardChanges(keeping: [], in: directory)
            let reopen = try reopenOwnerTests(current, in: directory)
            try await write(node.id, by: author, [
                .runFinished(run: run, outcome: "reported a broken test: \(problem.testName)"),
                .brokenTestReported(BrokenTestReport(testName: problem.testName, reason: problem.reason)),
            ] + reopen + [.phaseChanged(to: .specified)])
            await tracker.comment(on: node.ticket, "Broken test \(problem.testName): \(problem.reason). "
                + "Returned to the owner; changes to this ticket's tests must pass independent review again.")
            return "\(node.displayName) broken test → owner"
        }
        try await recordSuggestions(report.questions, on: node, role: .owner, by: author)

        let newCommit = try await workspace.commitAll(in: directory, message: "\(node.spec.id): \(node.spec.title)", author: run)
        let commit: String
        if let newCommit {
            commit = newCommit
        } else if current.recordedTests != nil {
            commit = try await workspace.head(of: directory)
        } else {
            throw AgentFailure("Owner submitted no changes.")
        }
        let changed = try await workspace.changedFiles(in: directory)
        var kinds: [EventKind] = []
        if !locked {
            let files = try committedTestFiles(in: directory, folder: feature ? testArea : folder)
            let own = feature ? files.filter {
                !existingTests.contains($0) || current.recordedTests?.files.contains($0) == true
            } : files
            let ownSet = Set(own)
            let allowed = allowedOtherTestUpdates(report.updatedTests + current.updatedOtherTests, of: current)
            let others = changed.filter { workspace.isInUpdatableTestArea($0) && !ownSet.contains($0) }
            let unlisted = others.filter { file in
                !allowed.contains { file == $0 || file.hasPrefix($0 + "/") }
            }
            let protected = policy.protectedPathViolations(changed)
            guard protected.isEmpty && unlisted.isEmpty else {
                throw AgentFailure("Owner changed protected or unlisted test paths: "
                    + Set(protected + unlisted).sorted().joined(separator: ", "))
            }
            guard !ownSet.isDisjoint(with: changed) else {
                throw AgentFailure("Owner submitted no acceptance-test changes in its own test scope.")
            }
            let structure = feature ? try featureTestStructure(in: own, directory: directory, ticket: node.ticket) : nil
            let suite = structure?.suite ?? node.spec.testTarget
            let updates: [EventKind] = !others.isEmpty || !current.updatedOtherTests.isEmpty
                ? [.otherTestsUpdated(files: others, digest: Hashing.digest(ofFiles: others, in: directory))]
                : []
            try await write(node.id, by: author, [.testsRecorded(files: own, suite: suite)] + updates)
            let recorded = await ledger.workingState().nodes[node.id] ?? current

            if let diagnostics = structure?.diagnostics, !diagnostics.isEmpty {
                return try await ownerPreflightFailed(diagnostics, log: "", node: recorded, author: author,
                                                      run: run, commit: commit)
            }
            // Unlike in relay, the implementation exists: no diagnostics are expected for missing APIs.
            try await workspace.prepareBuild(in: directory)
            let preflight = await ownerAcceptanceTestPreflight.compileTests(
                in: directory, testFolder: folder, testFiles: own, expectedAPI: [])
            try Task.checkCancellation()
            let checkResults: [CheckResult]
            switch preflight {
            case .diagnostics(let diagnostics, let log):
                return try await ownerPreflightFailed(diagnostics, log: log, node: recorded, author: author,
                                                      run: run, commit: commit)
            case .compiled:
                checkResults = [CheckResult(name: "acceptance-test compilation", passed: true, summary: "Compiled")]
            case .skipped:
                checkResults = []
            }
            let context = try await workspace.reviewContext(in: directory, against: requirementBranch(for: node.id))
            let result = try await review(recorded, stage: .acceptanceTests, context: context, in: directory,
                                          run: run, checkResults: checkResults)
            if !result.passed {
                return try await returnReviewFindings(result, stage: .acceptanceTests, node: recorded, run: run)
            }
            // Fixing the tests clears the draft's update record; restore only the paths still changed.
            kinds = [.testsFixed(digest: testsDigest(recorded, in: directory))]
                + (others.isEmpty ? [] : updates)
                + [.acceptanceCriterionProofsRecorded(report.acceptanceCriterionProofs)]
        }

        let assumptions = workflow.assumptions(in: report)
        kinds += [.runFinished(run: run, outcome: "submitted"), .assumptionsReported(role: .owner, assumptions: assumptions),
                  .changeSubmitted(run: run, commit: commit), .actualChangedFilesRecorded(files: changed),
                  .phaseChanged(to: .checking)]
        try await write(node.id, by: author, kinds)
        if workflow.guesswork == .autonomous && !assumptions.isEmpty {
            await tracker.comment(on: node.ticket, Self.assumptionsNote("Assumptions this work rests on", assumptions))
        }
        return "\(node.displayName) submitted by owner → Checking"
    }

    /// Keep the committed candidate and its file ownership, but make its own tests a draft again.
    func reopenOwnerTests(_ node: NodeState, in directory: URL) throws -> [EventKind] {
        guard node.testsDigest != nil else { return [] }
        if let tests = node.recordedTests {
            return [.testsRecorded(files: tests.files, suite: tests.suite)]
        }
        let files = try committedTestFiles(in: directory, folder: workspace.testFolder(for: node.spec))
        return [.testsRecorded(files: files, suite: node.spec.testTarget)]
    }

    func previousOwnerFailure(_ node: NodeState) async -> String? {
        for record in await ledger.records(for: node.id).reversed() {
            switch record.event.kind {
            case .changeSubmitted, .replanned:
                return nil
            case .brokenTestReported(let problem):
                return "\(problem.testName): \(problem.reason)"
            case .acceptanceTestPreflightFailed(let evidence):
                return evidence.details ?? evidence.summary
            case .reviewRecorded(let review) where !review.result.passed:
                let findings = review.result.allFindings
                return findings.isEmpty ? "The \(review.stage.rawValue) review did not pass but named no problem."
                    : findings.joined(separator: "\n")
            case .evidenceRecorded(let evidence) where !evidence.passed:
                return evidence.details.map { "\(evidence.summary)\n\($0)" } ?? evidence.summary
            case .attemptFailed(let summary), .reworkNeeded(let summary):
                return summary
            default:
                continue
            }
        }
        return nil
    }

    private func ownerPreflightFailed(
        _ diagnostics: [CompilerDiagnostic], log: String, node: NodeState, author: Participant,
        run: RunID, commit: String
    ) async throws -> String {
        let details = diagnostics.map { "\($0.file):\($0.line): \($0.message)" }.joined(separator: "\n")
        let summary = diagnostics.first.map { "\($0.file):\($0.line): \($0.message)" }
            ?? "Acceptance-test compilation failed without diagnostics."
        let artifact = try artifacts.put(named: "\(node.id)-\(run)-acceptance-test-preflight.log",
                                         contents: Data((details + "\n" + log).utf8))
        let evidence = Evidence(check: "acceptance-test compilation", passed: false, summary: summary,
                                specHash: node.spec.specHash, builtBy: run, checkedBy: run,
                                artifactPath: artifact.path, artifactSHA256: artifact.sha256, commit: commit,
                                details: details.isEmpty ? summary : details)
        try await write(node.id, by: author, [
            .runFinished(run: run, outcome: "acceptance-test preflight failed"),
            .attemptFailed(summary: summary), .acceptanceTestPreflightFailed(evidence), .phaseChanged(to: .specified),
        ])
        await tracker.comment(on: node.ticket, "Acceptance-test preflight failed; returned to the owner: \(summary). "
            + "See \(artifact.path). To guide a stopped run, comment and add harness:retry.")
        return try await escalateIfNeeded(node.id) ?? "\(node.displayName) preflight failed; owner will retry"
    }
}
