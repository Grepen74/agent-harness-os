import Foundation

extension Reconciler {
    func leafReviewer(singleOwner: Bool) -> (any Reviewer)? {
        team.reviewer ?? (singleOwner ? team.singleOwnerReviewer : nil)
    }

    func reviewsLeafChanges(_ node: NodeState, using workflow: Policy) -> Bool {
        pipeline(for: node, using: workflow) == .singleOwner || (team.reviewer != nil && workflow.review.requiresReview)
    }

    func reviewsLeafChange(_ node: NodeState, at level: ReviewLevel, using workflow: Policy) -> Bool {
        pipeline(for: node, using: workflow) == .singleOwner || level != .none
    }

    func review(_ node: NodeState, stage: ReviewStage, context: ReviewContext,
                in directory: URL, run: RunID, checkResults: [CheckResult] = []) async throws -> ReviewResult {
        let state = await ledger.workingState()
        let workflow = effectivePolicy(for: node.id, in: state)
        let singleOwner = pipeline(for: node, using: workflow) == .singleOwner
        guard let reviewer = leafReviewer(singleOwner: singleOwner) else { throw AgentFailure("No reviewer is assigned.") }
        let testFolder = workspace.testFolder(for: node.spec)
        let folder = testFolder + "/"
        let ownFiles = try node.recordedTests?.files ?? committedTestFiles(in: directory, folder: testFolder)
        var tests: [String: String] = [:]
        // Other work's tests the test author updated are shown, and at the change stage locked, like its own.
        let paths = Set(ownFiles).union(context.changedFiles.filter {
            $0.hasPrefix(folder) || workspace.isInUpdatableTestArea($0)
        })
        for path in paths {
            let file = directory.appending(path: path)
            if FileManager.default.fileExists(atPath: file.path) {
                tests[path] = try String(contentsOf: file, encoding: .utf8)
            }
        }
        let instructions = try reviewInstructions(for: node, in: state, worktree: directory)
        let earlier = singleOwner ? [] : await failedReviews(of: node.id, stage: stage).map(\.result.allFindings)
        let reports = stage == .acceptanceTests && !singleOwner
            ? await brokenTestsSinceTestsStarted(node.id) : []
        let reviewContext = singleOwner
            ? ReviewContext(baseBranch: context.baseBranch, commit: context.commit, fullDiff: context.fullDiff,
                            changedFiles: context.changedFiles, recentChanges: [], uiEvidence: context.uiEvidence)
            : context
        var results = checkResults
        // A rebase can require another change review in the landing queue. Include the recorded own-suite
        // result from before queueing, identifying which commit was actually checked.
        if results.isEmpty, stage == .change, singleOwner,
           let ownCheck = node.evidence.last(where: { $0.check == "own acceptance tests on branch" }) {
            results = ownCheck.checks ?? [CheckResult(name: ownCheck.check, passed: ownCheck.passed,
                                                      summary: ownCheck.summary)]
            if ownCheck.commit != context.commit {
                results = results.map {
                    CheckResult(name: $0.name, passed: $0.passed, summary: "Checked \(ownCheck.commit) before rebase: \($0.summary)",
                                failingTests: $0.failingTests)
                }
            }
        }
        let request = ReviewRequest(
            stage: stage, spec: node.spec, acceptanceTests: tests, context: reviewContext,
            instructions: instructions, directory: directory, earlierFindings: earlier, testFolder: folder,
            log: try? artifacts.liveFile(named: "\(node.id)-\(run)-\(stage.rawValue)-review.log"),
            brokenTestReports: reports, clarifications: await reviewClarifications(for: node, singleOwner: singleOwner),
            approvedTestUpdates: node.approvedTestUpdates, testFiles: node.recordedTests?.files,
            checkResults: results)
        // Record the reviewer without starting a second workflow claim on the same node.
        let reviewRun = Self.newRunID()
        let pin = state.lineage(of: node.id).last?.requirementWorkflowPin
        let pinnedSettings = pin?.settings.runSettings(for: .reviewer)
        let settings = pin == nil ? team.runSettings?(.reviewer) : pinnedSettings
        let configured = pinnedSettings.map { [EventKind.agentConfigured(run: reviewRun, settings: $0)] } ?? []
        try await write(node.id, by: .reconciler, configured
            + agentConfiguration(reviewRun, role: .reviewer, settings: settings, node: node, effective: workflow,
                                 pinnedWorkflowFingerprint: pin?.fingerprint))
        let recordedReview = try await recordingGuardHits(node.id, run: run, pinnedSettings: pinnedSettings) {
            try await watchingUserGitState(node, run: run) { try await reviewer.review(request) }
        }
        try await recordExecutedConfiguration(recordedReview.recording, node: node.id, run: reviewRun)
        try await recordAgentUsage(recordedReview.recording.usage, node: node.id, run: run)
        var result = try recordedReview.result.get()
        try Task.checkCancellation()
        let after = try await workspace.reviewContext(in: directory, against: context.baseBranch)
        guard after.commit == context.commit, after.fullDiff == context.fullDiff,
              Set(after.changedFiles) == Set(context.changedFiles) else {
            throw AgentFailure("The candidate changed during review. Check the reviewer, then add harness:retry.")
        }
        if stage == .change {
            let areas = node.spec.touches + context.changedFiles
            let isUI = areas.contains { path in
                path.split(separator: "/").contains { component in
                    let name = component.lowercased()
                    return name.hasSuffix("ui") || ["views", "windows"].contains(name)
                        || name.hasSuffix("view.swift") || name.hasSuffix("window.swift")
                }
            }
            if isUI {
                var missing: [String] = []
                if context.uiEvidence?.snapshotPaths.isEmpty != false { missing.append("UI snapshot evidence is required.") }
                if context.uiEvidence?.windowsOpened != true { missing.append("Evidence that windows open is required.") }
                if context.uiEvidence?.windowsClosed != true { missing.append("Evidence that windows close is required.") }
                if workflow.review.level(for: areas) == .agentAndHuman {
                    if context.uiEvidence?.beforeScreenshot?.isEmpty != false {
                        missing.append("A before screenshot is required for human UI review.")
                    }
                    if context.uiEvidence?.afterScreenshot?.isEmpty != false {
                        missing.append("An after screenshot is required for human UI review.")
                    }
                }
                if !missing.isEmpty {
                    let settings = result.settings
                    result = ReviewResult(passed: false, findings: result.findings + missing, testFindings: result.testFindings,
                                          followUps: result.followUps, model: result.model,
                                          unavailableModels: result.unavailableModels)
                    result.settings = settings
                }
            }
        }
        let reported = Set(await ledger.records(for: node.id).flatMap { record -> [String] in
            guard case .reviewRecorded(let review) = record.event.kind else { return [] }
            return review.result.followUps ?? []
        })
        try await write(node.id, by: .reconciler, [.reviewRecorded(ReviewRecord(
            stage: stage, result: result, commit: context.commit, uiEvidence: context.uiEvidence, run: reviewRun))])
        // Later rounds and re-reviews often repeat a follow-up: the ticket gets each one once.
        if let followUps = result.followUps?.filter({ !reported.contains($0) }), !followUps.isEmpty {
            await tracker.comment(on: node.ticket, "📝 The \(stage.rawValue) review noted follow-ups. They don't block this "
                + "ticket; create tickets for those you want:\n" + followUps.map { "- \($0)" }.joined(separator: "\n"))
        }
        return result
    }

    private func reviewClarifications(for node: NodeState, singleOwner: Bool) async -> [Clarification] {
        let clarifications = await ledger.workingState().clarifications(for: node.id)
        guard singleOwner, !clarifications.isEmpty else { return clarifications }
        // Clarifications pair human answers with the original questions, which may quote the owner's report.
        let ownerQuestions = Set(await ledger.records(for: node.id).flatMap { record -> [String] in
            switch record.event.kind {
            case .questionsRaised(.owner, let questions), .suggestionsReported(.owner, let questions):
                return questions.map(\.question)
            default:
                return []
            }
        })
        return clarifications.map { clarification in
            var answer = clarification
            answer.questions.removeAll(where: ownerQuestions.contains)
            return answer
        }
    }

    /// This stage's failed reviews of the node's current work, oldest first. Rounds start over when a person
    /// steps in (resets attempts, answers or retries from "needs input", has the tests rewritten with
    /// harness:retest, or replans or corrects the node): earlier reviews were of work they changed or discarded.
    /// They also start over after this stage's review passes: the findings before it were fixed, and work
    /// coming back later (a broken test, say) is a new review.
    func failedReviews(of id: NodeID, stage: ReviewStage) async -> [ReviewRecord] {
        ReviewBudget.failures(in: await ledger.records(for: id), stage: stage)
    }

    func returnReviewFindings(_ result: ReviewResult, stage: ReviewStage,
                                     node: NodeState, run: RunID, directory: URL? = nil) async throws -> String {
        let failures = await failedReviews(of: node.id, stage: stage)
        let workflow = await effectivePolicy(for: node.id)
        let maxRounds = workflow.review.maxRounds
        let converging = failures.count >= maxRounds && Self.isConverging(failures)
            && failures.count < Self.convergingRoundLimit(maxRounds)
        // Problems in the tests go back to the test author even in the last round: the implementer can't fix them,
        // and a person would only send them there too. The ticket's run budget bounds the rounds.
        let singleOwner = pipeline(for: node, using: workflow) == .singleOwner
        let testProblems = stage == .change && !(result.testFindings ?? []).isEmpty
        let escalated = failures.count >= maxRounds && !converging && (singleOwner || !testProblems)
        // The implementer may not change the ticket's acceptance tests: problems in them go to the test author.
        let toTestAuthor = !singleOwner && (stage == .acceptanceTests || (result.testFindings != nil && !escalated))
        let writer = singleOwner ? "owner" : toTestAuthor ? "test author" : "implementer"
        let findings = result.allFindings.joined(separator: "\n")
        // Each round repeats the earlier findings still unfixed, so only the last round's are open.
        let earlier = failures.dropLast().flatMap(\.result.allFindings)
        let history = earlier.isEmpty ? "" : "Earlier rounds (fixed unless repeated above):\n"
            + earlier.joined(separator: "\n") + "\n"
        // Reviews that keep finding new problems usually mean the ticket is too big for one change: retrying the
        // same ticket rarely converges, so the escalation suggests splitting it before trying again.
        let reason = escalated
            ? "\(stage.rawValue) review didn't pass in \(failures.count) rounds. Still open:\n\(findings)\n\(history)"
                + "If each round found new problems, the ticket is probably too big for one change: split it into "
                + "smaller tickets (narrow its criteria and add the rest as new tickets, or harness:replan its parent "
                + "before building starts). Otherwise comment with guidance, then add harness:retry."
            : "\(stage.rawValue) review findings:\n\(findings)\n"
                + (converging ? "Review round \(failures.count) of at most \(Self.convergingRoundLimit(maxRounds)): "
                    + "every earlier finding was fixed and no more new ones were found than in the round before, so it carries on.\n" : "")
                + "Sent back to the \(writer), whose next run starts on its own with these findings. Nothing to do now; "
                + "a comment with guidance reaches the runs that start after it."
        var keptImplementation: [String] = []
        if stage == .change, toTestAuthor, let directory {
            // The implementation may be fine: the implementer continues from it once the tests are fixed.
            do {
                keptImplementation = try await workspace.keepImplementation(directory, for: node.id)
            } catch {
                // Resetting now would lose the implementation: the branch stays as it is, for a person.
                let reason = "Change review found problems in this ticket's acceptance tests, but the implementation "
                    + "couldn't be kept before sending them back (\(error)). The branch is unchanged.\nFindings:\n"
                    + "\(findings)\nCheck the repo, then add harness:retest (or comment and add harness:retry)."
                try await write(node.id, by: .reconciler, [.runFinished(run: run, outcome: "review findings"),
                                                           .phaseChanged(to: .ready), .flagSet(.escalated, reason: reason)])
                await tracker.comment(on: node.ticket, "⚠️ Needs a human: " + reason)
                return "\(node.displayName) review findings → Needs human (implementation not kept)"
            }
            try await workspace.resetForRework(directory)
        }
        let reopenOwner = singleOwner && testProblems
        var kinds: [EventKind] = [
            .runFinished(run: run, outcome: "review findings"),
        ]
        if reopenOwner {
            kinds += try reopenOwnerTests(node, in: directory ?? workspace.worktree(for: node.id))
        }
        kinds.append(.phaseChanged(to: stage == .acceptanceTests || toTestAuthor || reopenOwner ? .specified : .ready))
        if escalated { kinds.append(.flagSet(.escalated, reason: reason)) }
        try await write(node.id, by: .reconciler, kinds)
        if stage == .change, toTestAuthor {
            await tracker.comment(on: node.ticket, "🔁 Change review found problems in this ticket's acceptance tests, "
                + "sent back to the test author:\n\(findings)"
                + (keptImplementation.isEmpty ? "" : "\nThe implementation (\(keptImplementation.count) files) is kept: "
                    + "the implementer continues from it once the tests are fixed."))
        } else {
            await tracker.comment(on: node.ticket, reason)
        }
        return "\(node.displayName) review findings → \(escalated ? "Needs human" : writer)"
    }

    /// Whether reviews are converging: the latest round repeated none of the earlier findings (each was fixed, so
    /// all it found starts with "New:") and found no more problems than the round before (one new problem after
    /// one fixed is still progress). Past `maxRounds`, such work carries on instead of escalating, up to
    /// `convergingRoundLimit`.
    static func isConverging(_ failures: [ReviewRecord]) -> Bool {
        ReviewBudget.isConverging(failures)
    }

    static func convergingRoundLimit(_ maxRounds: Int) -> Int { ReviewBudget.convergingRoundLimit(maxRounds) }
}
