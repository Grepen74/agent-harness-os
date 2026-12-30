import Foundation

extension Reconciler {
    // MARK: Intake: signals from people, news from other systems

    struct Rejection: Error { let reason: String }
    /// Every agent slot is taken: the signal stays on the ticket and is handled in a later round.
    struct WaitingForSlot: Error {}

    /// With `waitingForPreviews`, a preview started here finishes before the next signal is handled (the
    /// simulator's Step and tests that expect each round to finish its work).
    func intakeSignals(_ report: inout RoundReport, waitingForPreviews: Bool = false) async {
        await intakeSignals(&report, waitingForPreviews: waitingForPreviews, signals: await tracker.pendingSignals())
    }

    func intakeSignals(_ report: inout RoundReport, waitingForPreviews: Bool, signals: [Signal]) async {
        await reclaimInterruptedPreviews(&report)
        for signal in signals {
            let node = await ledger.workingState().node(forTicket: signal.ticket)
            do {
                let person: String
                switch signal.setBy {
                case .human(let name):
                    person = name
                case .benchmark(let name) where name == benchmarkPerson:
                    let allowed: [HarnessCommand] = [.breakdown, .build, .go]
                    guard allowed.contains(signal.command) else {
                        throw Rejection(reason: "A benchmark may only use \(allowed.map(\.label).joined(separator: ", ")).")
                    }
                    person = name
                default:
                    throw Rejection(reason: "Only humans can request harness work; this label was set by \(signal.setBy.label).")
                }
                let reply = try await handle(signal, from: person)
                if signal.command != .repin {
                    try await write(node?.id, by: signal.setBy, [
                        .signalAccepted(ticket: signal.ticket, command: signal.command, reply: reply)])
                }
                await tracker.consume(signal, reply: "✅ \(signal.command.label): \(reply)")
                if signal.command == .retest, let node, node.leafTier?.tier != node.effectiveLeafTier {
                    await postLeafTier(for: node.id)
                }
                report.actions.append("\(signal.ticket): \(signal.command.label) accepted")
                if waitingForPreviews, signal.command == .preview, let preview = previewRuns[signal.ticket] {
                    await preview.task.value
                }
            } catch is WaitingForSlot {
                report.actions.append("\(signal.ticket): \(signal.command.label) waits for a free agent slot")
            } catch let rejection as Rejection {
                try? await write(node?.id, by: .reconciler, [
                    .signalRejected(ticket: signal.ticket, command: signal.command, reason: rejection.reason)])
                let state = await ledger.workingState()
                let steps = await nextSteps(for: signal.ticket, in: state)
                await tracker.consume(signal, reply: "❌ \(signal.command.label): \(rejection.reason)" + Self.whatYouCanDo(steps))
                report.actions.append("\(signal.ticket): \(signal.command.label) rejected")
            } catch {
                report.actions.append("⚠️ \(signal.ticket): \(error)")
            }
        }
    }

    // MARK: Previews

    /// A preview claims a decomposer job without starting a node's workflow, since
    /// accepting the preview skips the breakdown. Whatever happens, the ticket hears how it ended.
    private func runPreview(of ticket: Ticket, answers: [Clarification], run: RunID, planned: AgentRunSettings?) async {
        let spec = Planner.rootSpec(for: ticket)
        var started = false
        let outcome: String
        var comment: String?
        do {
            let (job, codebase) = try await startDecomposerJob(
                run, spec: spec, node: nil, before: [.previewStarted(ticket: ticket.key, node: spec.id, run: run)])
            started = true
            let log = try? artifacts.liveFile(named: AgentLog.fileName(node: spec.id, run: run))
            let (breakdown, fellBack) = try await propose(spec, ticketKey: ticket.key, clarifications: answers,
                                                         log: log, job: job, node: nil, codebase: codebase, using: policy)
            try Task.checkCancellation()
            let ranWith = (fellBack ?? planned).map { "Proposed by \($0.model), reasoning effort \($0.effort) (\(run)).\n" } ?? ""
            let questions = policy.questions(in: breakdown.report, role: .decomposer)
            if !questions.isEmpty {
                // Nothing is recorded: answers in comments below this are read by the next preview, and kept
                // once the ticket is adopted (breakdown or go).
                await tracker.comment(on: ticket.key, """
                    \(Self.previewQuestionsMarker):
                    \(Self.numbered(questions))
                    \(Self.questionReplyInstructions(for: questions, then: .preview))
                    """)
                outcome = "questions posted; no preview recorded"
            } else {
                await postProceedingOnSuggestions(breakdown.report.questions, on: ticket.key, forPreview: true)
                let children = Planner.childSpecs(parent: spec, proposals: breakdown.children)
                let tierSignals = Planner.leafTierSignals(
                    for: children, from: breakdown.children, existingComponents: workspace.existingComponents())
                let number = (await ledger.workingState().previews[ticket.key]?.number ?? 0) + 1
                try await write(nil, by: .reconciler, [
                    .previewRecorded(ticket: ticket.key, number: number, specHash: spec.specHash, proposal: children)]
                    + (tierSignals.isEmpty ? [] : [
                        .previewTierSignalsRecorded(ticket: ticket.key, number: number, signals: tierSignals)]))
                // Accepting the preview accepts its assumptions too: they aren't asked about again. The suggested
                // answers it went with are listed above, not again here.
                await tracker.comment(on: ticket.key, """
                    🔍 Preview #\(number). Nothing has been created.
                    \(ranWith)\(Planner.describe(children, under: ticket.title))\(Self.assumptionsNote("Assumptions the decomposer made", policy.ownAssumptions(in: breakdown.report)))
                    Accept with label harness:breakdown, or edit the ticket and preview again.
                    """)
                outcome = "preview #\(number) posted"
            }
        } catch let stop as Ledger.RunBudgetReached {
            outcome = stop.description
            comment = "⏹ \(HarnessCommand.preview.label) (\(run)): \(outcome)"
        } catch {
            let stopped = previewStops[run] ?? shutdownReason.map { "stopped: \($0)" }
                ?? (error is CancellationError || Task.isCancelled ? "stopped" : nil)
            outcome = stopped ?? "failed: \(error)"
            comment = "\(stopped == nil ? "❌" : "⏹") \(HarnessCommand.preview.label) (\(run)) \(outcome). " +
                "Nothing has been created. Add \(HarnessCommand.preview.label) again to preview it."
        }
        // Not cancelled with the run: a stopped preview still says so, on the ticket and in the ledger.
        await Task { [comment] in
            if let comment { await self.tracker.comment(on: ticket.key, comment) }
            if started {
                do {
                    try await self.ledger.append([
                        LedgerEvent(node: nil, by: .reconciler, kind: .runFinished(run: run, outcome: outcome)),
                        LedgerEvent(node: nil, by: .reconciler,
                                    kind: .previewFinished(ticket: ticket.key, run: run, outcome: outcome))])
                } catch {
                    self.lifecycleFailure = "Couldn't finish \(run): \(error)"
                }
            }
        }.value
        completedActions.append("\(ticket.key): preview → \(outcome)")
        previewRuns[ticket.key] = nil
        previewStops[run] = nil
    }

    /// A preview the ledger says is running but no task of this harness runs was cut off by a restart.
    func reclaimInterruptedPreviews(_ report: inout RoundReport) async {
        let state = await ledger.workingState()
        for preview in state.runningPreviews.values where previewRuns[preview.ticket]?.run != preview.run {
            let claimed = !state.jobExecutions(for: preview.run).isEmpty
            let outcome = claimed ? Ledger.expiredLocalClaim : "abandoned: harness restarted"
            let finish: [EventKind] = state.jobHistory.unfinishedRuns.contains(preview.run)
                ? [.runFinished(run: preview.run, outcome: outcome)] : []
            do {
                try await write(nil, by: .reconciler, finish + [
                    .previewFinished(ticket: preview.ticket, run: preview.run, outcome: outcome)])
            } catch {
                report.actions.append("Couldn't reclaim preview \(preview.run): \(error)")
                continue
            }
            await tracker.comment(on: preview.ticket, "⚠️ \(HarnessCommand.preview.label) (\(preview.run)) was interrupted: " +
                "the harness restarted. Nothing has been created. Add \(HarnessCommand.preview.label) again to preview it.")
            report.actions.append("\(preview.ticket): preview → \(outcome)")
        }
    }

    private func handle(_ signal: Signal, from person: String) async throws -> String {
        let author = signal.setBy
        guard policy.allowedSignals.contains(signal.command) else {
            let allowed = HarnessCommand.allCases.filter(policy.allowedSignals.contains).map(\.label)
            throw Rejection(reason: "\(signal.command.label) isn't enabled here. Available: \(allowed.joined(separator: ", ")).")
        }
        guard let ticket = await tracker.ticket(signal.ticket) else { throw Rejection(reason: "Ticket not found.") }
        var state = await ledger.workingState()
        var node = state.node(forTicket: ticket.key)
        if let node, node.spec.parent == nil, node.pullRequestState == .merged,
           signal.command != .preview {
            throw Rejection(reason: "Pull request \(node.pullRequestURL ?? "") was merged. Open a follow-up ticket for further work; this requirement is Done.")
        }
        if let replanned = state.superseded[ticket.key], node == nil {
            throw Rejection(reason: "Superseded: \(replanned) was replanned and this ticket is no longer part of it.")
        }
        // These can discard or rewrite a working copy, so not while a step is reserved or running below the
        // node, including one that hasn't recorded its claim yet. A diagnosis only advises a person, and this
        // person is acting now: it's stopped rather than waited for.
        if [.retry, .retest, .replan, .updateTest].contains(signal.command), let current = node {
            let busy = state.subtree(of: current.id).filter { busyNodes.contains($0.id) || $0.activeRun != nil }
            if let working = busy.first(where: { $0.activeRun?.role != .diagnoser }) {
                throw Rejection(reason: "An agent is working on \(workLink(working)) right now. Wait for it to finish, " +
                    "then add \(signal.command.label) again if it's still needed.")
            }
            for diagnosing in busy {
                guard let run = diagnosing.activeRun?.run else { continue }
                do { try await stopRun(run, by: person) } catch {
                    throw Rejection(reason: "Couldn't stop the diagnosis of \(workLink(diagnosing)) (\(error)). " +
                        "Add \(signal.command.label) again.")
                }
            }
            if !busy.isEmpty {
                state = await ledger.workingState()
                node = state.node(forTicket: ticket.key)
            }
        }

        switch signal.command {
        case .stop:
            let activeRun = node.flatMap { node in
                node.activeRun.flatMap { ownedRuns[node.id] == $0.run ? $0.run : nil }
            }
            let run = previewRuns[ticket.key]?.run ?? activeRun
            guard let run else {
                throw Rejection(reason: "Nothing to stop: this ticket has no active run.")
            }
            do {
                try await stopRun(run, by: person)
            } catch {
                throw Rejection(reason: "Couldn't stop \(run) (\(error)). Add \(signal.command.label) again.")
            }
            return "stopped \(run). Add \(HarnessCommand.retry.label) to resume work, or "
                + "\(HarnessCommand.preview.label) to run a new preview."

        case .preview:
            // A preview does NOT adopt the ticket and creates nothing (doc 05 §3). Its decomposer runs in the
            // background, in one of the agent slots, so rounds (and other work) go on meanwhile.
            let problems = policy.readinessProblems(ticket)
            guard problems.isEmpty else { throw Rejection(reason: "Not ready yet. Missing: \(problems.joined(separator: ", ")).") }
            if let running = previewRuns[ticket.key] {
                throw Rejection(reason: "A preview of this ticket is already running (\(running.run)). " +
                    "Its result will be posted here when it's done.")
            }
            let answers = try (node?.clarifications ?? []) + Self.newPreviewAnswers(on: ticket, for: node)
            if let runBudget {
                do { try await ledger.checkRunBudget(runBudget) }
                catch let stop as Ledger.RunBudgetReached { throw Rejection(reason: stop.description) }
            }
            guard quietLandings == 0, slotsInUse < max(1, policy.maxParallelAgents) else { throw WaitingForSlot() }
            let run = Self.newRunID()
            let planned = team.runSettings?(.decomposer)
            previewRuns[ticket.key] = (run, Task { await self.runPreview(of: ticket, answers: answers, run: run, planned: planned) })
            let with = planned.map { " with \($0.model), reasoning effort \($0.effort)" } ?? ""
            return "previewing\(with) (\(run)). The proposed breakdown will be posted here when it's done; " +
                "meanwhile it's listed under Running now in the harness app."

        case .breakdown:
            if let node {
                guard node.spec.kind == .composite else {
                    throw Rejection(reason: "\(node.spec.id) is a leaf: small enough to build as it is, so there is nothing " +
                        "to break down. If it turns out too big, that's a spec change and its parent re-plans (doc 02 §8–9; not in this mock).")
                }
                guard !node.gates.contains(.breakdown) else { throw Rejection(reason: "Breakdown is already approved.") }
                try await writeOpeningGates(node.spec, by: author,
                    [.gateOpened(.breakdown)] + Self.answerEvents(on: ticket, for: node, by: author), in: state)
                return "breakdown approved"
            }
            let problems = policy.readinessProblems(ticket)
            guard problems.isEmpty else { throw Rejection(reason: "Not ready yet. Missing: \(problems.joined(separator: ", ")).") }
            let spec = Planner.rootSpec(for: ticket)
            let preview = try Self.currentPreview(of: ticket, spec: spec, in: state)
            // Adoption: from now on the harness owns the node; the ticket shows a projection of it.
            try await writeOpeningGates(spec, by: author, [.nodeCreated(spec: spec, ticket: ticket.key), .gateOpened(.breakdown)]
                + Self.answerEvents(on: ticket, for: nil, by: author), in: state)
            return "adopted; breakdown approved" +
                (preview.map { " (will create exactly preview #\($0.number))" } ?? "") + "\n" + spec.trackerSummary

        case .build:
            guard let node else { throw Rejection(reason: "Not adopted yet. Approve a breakdown first (harness:breakdown).") }
            guard node.phase != .specified || node.spec.kind != .composite else {
                throw Rejection(reason: "The breakdown isn't finished yet. Try again when the child tickets exist.")
            }
            let reviews: [NodeState]
            if case .benchmark = author, state.benchmarkSession != nil {
                reviews = benchmarkReviews(under: node.id, in: state, onBehalfOf: person).filter { !$0.awaitingHumanReview }
            } else {
                reviews = waitingForReview(under: node.id, in: state, for: author)
            }
            guard !node.gates.contains(.build) || !reviews.isEmpty else { throw Rejection(reason: "Build is already approved.") }
            if !node.gates.contains(.build) {
                try await writeOpeningGates(node.spec, by: author, [.gateOpened(.build)], in: state)
            }
            return "build approved for \(node.spec.id) and everything below it" + (try await approve(reviews, by: author))

        case .retry:
            if let node, node.spec.parent == nil, node.pullRequestState == .closed {
                guard policy.pullRequests else {
                    throw Rejection(reason: "Push / open pull requests is disabled. Enable it before adding harness:retry to reopen \(node.pullRequestURL ?? "").")
                }
                try await write(node.id, by: .human(person), [.requirementPublicationRetryRequested])
                return "publication will push the branch and reopen the same pull request \(node.pullRequestURL ?? ""); no agent rework is started"
            }
            if let node, node.spec.parent == nil, node.requirementVerificationStarted,
               node.requirementVerification?.passed != true, !node.requirementMerged {
                try await write(node.id, by: .human(person), [.requirementVerificationRetryRequested])
                return "final verification will run again on the requirement branch; no agent rework is started"
            }
            if let node, node.spec.parent == nil, node.publicationFailure != nil {
                try await write(node.id, by: .human(person), [.requirementPublicationRetryRequested])
                return "publication will push and open or update the same pull request again; no agent rework is started"
            }
            if let node, node.flags[.needsInput] != nil {
                return try await resume(node, answeredOn: ticket, by: person)
            }
            // A stopped node with old suggestions is retried as usual unless the person corrects one by number.
            if let node, !node.suggestedAnswers.isEmpty,
               node.flags[.escalated] == nil || Self.latestCorrectionComment(on: ticket, for: node) != nil {
                return try await correctSuggestion(on: node, ticket: ticket, in: state)
            }
            if let node, node.flags[.escalated] == nil, let comment = ticket.comments.last(where: \.isHumanInput),
               Self.corrections(in: comment.text) != nil {
                return try await correctSuggestion(on: node, ticket: ticket, in: state)
            }
            guard let node, node.flags[.escalated] != nil else {
                throw Rejection(reason: "Nothing to retry: retrying only continues work that stopped: " +
                    "an escalation, or questions or a review waiting for you.")
            }
            try await write(node.id, by: .human(person), [.flagCleared(.escalated), .attemptsReset])
            return "escalation cleared; attempts reset"

        case .retest:
            return try await retest(node, ticket: ticket, by: person)

        case .tierLow:
            return try await setLeafTier(.low, on: node, by: author)
        case .tierMedium:
            return try await setLeafTier(.medium, on: node, by: author)
        case .tierHigh:
            return try await setLeafTier(.high, on: node, by: author)

        case .updateTest:
            return try await approveConflictingTest(node, ticket: ticket, by: person, in: state)

        case .replan:
            return try await replan(node, ticket: ticket, by: person)

        case .repin:
            return try await repinWorkflow(on: ticket.key, by: author, in: state)

        case .go:
            // Both gates at once: the readiness checks for both run now, so nothing stops halfway for lack
            // of permission. Production: also checks the build budget is set (doc 05 §5).
            if let node {
                if case .benchmark = author, state.benchmarkSession != nil {
                    guard node.awaitingHumanReview, node.flags[.needsInput] == nil,
                          node.flags[.escalated] == nil, !node.ticketClosed else {
                        throw Rejection(reason: "This ticket has no pending change review to approve.")
                    }
                    return "change review approved" + (try await approve([node], by: author))
                }
                let missing = [Gate.breakdown, .build].filter { !node.gates.contains($0) }
                let reviews = waitingForReview(under: node.id, in: state, for: author).filter {
                    !$0.awaitingHumanReview && !$0.awaitingOwnerAssumptionApproval
                }
                guard !missing.isEmpty || !reviews.isEmpty else { throw Rejection(reason: "Breakdown and build are already approved.") }
                if !missing.isEmpty {
                    try await writeOpeningGates(node.spec, by: author, missing.map { .gateOpened($0) }
                        + Self.answerEvents(on: ticket, for: node, by: author), in: state)
                }
                let approved = missing.isEmpty ? "build" : missing.map(\.rawValue).joined(separator: " and ")
                return "\(approved) approved for \(node.spec.id) and everything below it" + (try await approve(reviews, by: author))
            }
            let problems = policy.readinessProblems(ticket)
            guard problems.isEmpty else { throw Rejection(reason: "Not ready yet. Missing: \(problems.joined(separator: ", ")).") }
            let spec = Planner.rootSpec(for: ticket)
            _ = try Self.currentPreview(of: ticket, spec: spec, in: state)
            try await writeOpeningGates(spec, by: author, [
                .nodeCreated(spec: spec, ticket: ticket.key), .gateOpened(.breakdown), .gateOpened(.build)]
                + Self.answerEvents(on: ticket, for: nil, by: author), in: state)
            return "adopted; breakdown and build approved: it will be broken down, built and checked without stopping\n"
                + spec.trackerSummary
        }
    }

    /// Discards an obsolete leaf worktree and starts test authoring again from the latest landing branch.
    private func retest(_ node: NodeState?, ticket: Ticket, by person: String) async throws -> String {
        guard let node else {
            throw Rejection(reason: "Not adopted yet, so there are no acceptance tests to rewrite.")
        }
        guard node.landedCommit == nil else {
            throw Rejection(reason: "\(node.spec.id) has already landed, so its acceptance tests cannot be replaced.")
        }
        guard node.spec.kind == .leaf,
              node.flags[.escalated] != nil || node.flags[.needsInput] != nil else {
            throw Rejection(reason: "Nothing to retest. \(HarnessCommand.retest.label) only rewrites acceptance tests " +
                "for a leaf that is escalated or waiting for input.")
        }

        try await workspace.removeWorktree(for: node.id)
        var kinds: [EventKind] = []
        if let feedback = Self.answer(on: ticket) {
            kinds.append(.questionsAnswered(Clarification(
                questions: ["Feedback for rewriting the acceptance tests"],
                answer: feedback
            )))
        }
        if node.flags[.needsInput] != nil { kinds.append(.flagCleared(.needsInput)) }
        if node.flags[.escalated] != nil { kinds.append(.flagCleared(.escalated)) }
        kinds.append(.phaseChanged(to: .specified))
        try await write(node.id, by: .human(person), kinds)
        let writer = pipeline(forTier: node.leafTier?.tier, using: await effectivePolicy(for: node.id))
            == .singleOwner ? "owner" : "test author"
        return "current working copy and tests discarded; the \(writer) will rewrite them from the latest landing branch"
    }

    private static func answerEvents(on ticket: Ticket, for node: NodeState?, by author: Participant) throws -> [EventKind] {
        guard author.isHuman else { return [] }
        return try newPreviewAnswers(on: ticket, for: node).map { .questionsAnswered($0) }
    }

    /// The preview adopting this ticket builds exactly (doc 05 §3), if any. Refused when answers were given
    /// after it: it was proposed without them, and they would be recorded but never used.
    private static func currentPreview(of ticket: Ticket, spec: NodeSpec, in state: WorkingState) throws -> Preview? {
        guard let preview = state.previews[ticket.key], preview.specHash == spec.specHash else { return nil }
        guard let recorded = preview.recordedAt,
              try newPreviewAnswers(on: ticket, for: nil).contains(where: { ($0.answeredAt ?? .distantPast) > recorded })
        else { return preview }
        throw Rejection(reason: "Answers were given after preview #\(preview.number), so it doesn't use them. " +
            "Add \(HarnessCommand.preview.label) to see the breakdown with them first.")
    }

    /// Leaves below `id` (or `id` itself) waiting for build, assumption, or landing approval.
    func waitingForReview(under id: NodeID, in state: WorkingState, for author: Participant) -> [NodeState] {
        state.subtree(of: id).filter { node in
            if node.awaitingHumanReview { return true }
            // An owner's assumptions are a person's decision; a benchmark doesn't approve them.
            if node.awaitingOwnerAssumptionApproval { return author.isHuman }
            guard let reason = node.flags[.needsInput], node.openQuestions.isEmpty, node.phase == .ready else { return false }
            // Acceptance-test reviews are stored as a needs-input flag, as are unrelated requests for a person.
            return author.isHuman || (reason.hasPrefix(Self.acceptanceTestReviewPrompt) && reason.contains(HarnessCommand.build.label))
        }
    }

    /// Approves the leaves waiting for review; a checked owner submission can go straight to landing.
    private func approve(_ reviews: [NodeState], by author: Participant) async throws -> String {
        for node in reviews {
            if let commit = node.pendingHumanReview {
                try await write(node.id, by: author, [.humanReviewApproved(commit: commit)])
            } else {
                var kinds: [EventKind] = [.flagCleared(.needsInput)]
                // Older owner holds were recorded before checking; those still need their own checks and review.
                if node.awaitingOwnerAssumptionApproval, let submission = node.lastSubmission,
                   let review = node.reviews.last(where: { $0.stage == .change }),
                   review.commit == submission.commit, review.result.passed {
                    kinds.append(.phaseChanged(to: .landing))
                }
                try await write(node.id, by: author, kinds)
            }
        }
        return reviews.isEmpty ? "" : "; review approved for \(reviews.map(\.ticket).joined(separator: ", "))"
    }
}
