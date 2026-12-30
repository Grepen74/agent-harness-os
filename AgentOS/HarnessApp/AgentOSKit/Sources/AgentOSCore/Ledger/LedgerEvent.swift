import Foundation

/// The only thing ever written to the ledger. Typed, never free-text commands.
public struct LedgerEvent: Codable, Sendable {
    /// Doubles as the idempotency key: appending the same id twice is a no-op.
    public let id: UUID
    public let node: NodeID?
    public let by: Participant
    public let kind: EventKind
    public let at: Date

    public init(node: NodeID?, by: Participant, kind: EventKind, id: UUID = UUID(), at: Date = Date()) {
        self.id = id
        self.node = node
        self.by = by
        self.kind = kind
        self.at = at
    }
}

public enum PassingCheckKind: String, Codable, Sendable, Equatable {
    case preCheck
    case landingCheck
}

public struct LandedWorkItem: Codable, Sendable, Equatable {
    public let ticket: String
    public let title: String
    public let commit: String

    public init(ticket: String, title: String, commit: String) {
        self.ticket = ticket
        self.title = title
        self.commit = commit
    }
}

public enum BrokenTestRoutingOutcome: String, Codable, Sendable {
    case sentBackToTestAuthor
    case waitingForPerson
    /// The broken test belongs to other work, so no agent may change it.
    case otherTestWaitingForPerson
}

public enum EventKind: Codable, Sendable {
    case benchmarkSessionStarted(BenchmarkSessionContext)
    // Signals (doc 05): recorded whether accepted or not, for the audit trail.
    case signalAccepted(ticket: String, command: HarnessCommand, reply: String)
    case signalRejected(ticket: String, command: HarnessCommand, reason: String)
    case commentIgnored(ticket: String, commentID: UUID, author: Participant)
    case ticketDescriptionObserved(ticket: String, description: TicketDescription)
    /// A dry-run breakdown. Nothing is created; accepting it later creates exactly this.
    case previewRecorded(ticket: String, number: Int, specHash: String, proposal: [NodeSpec])
    case previewTierSignalsRecorded(ticket: String, number: Int, signals: [LeafTierSignals])
    /// A preview's decomposer started; it runs in the background and claims nothing. `node` is the ID the
    /// ticket's node would get, which names the run's log.
    case previewStarted(ticket: String, node: NodeID, run: RunID)
    /// How that run ended: posted, questions asked, failed, stopped or abandoned.
    case previewFinished(ticket: String, run: RunID, outcome: String)
    case breakdownChecked(ticket: String, check: BreakdownCheckFeedback)
    case breakdownRetryRequested(ticket: String, feedback: BreakdownCheckFeedback)

    // Structure (doc 02 §1–2)
    case nodeCreated(spec: NodeSpec, ticket: String)
    case linkAdded(TypedLink)
    /// The leaf check (doc 02 §4) found the node small enough to build as it is: no children.
    case becameLeaf(touches: [String], predictedPaths: [String]? = nil)
    case leafTierRecorded(tier: LeafTier, signals: LeafTierSignals, source: LeafTierSource)
    /// `harness:replan`: the node takes `spec` (re-read from its ticket) and starts over as just adopted, without
    /// gates. Its children wait, paused, for its next breakdown (`breakdownRevised`).
    case replanned(spec: NodeSpec)
    /// A replanned node's new breakdown, compared with its old children: those it still contains unchanged (same
    /// spec fingerprint) are `kept` with their tests and approvals, taking the new spec's touches and dependencies;
    /// the others are `dropped`: gone from the working state, their tickets closed as superseded.
    case breakdownRevised(kept: [NodeSpec], dropped: [NodeID])
    /// Final child IDs in approved breakdown order, recorded after child ticket creation.
    /// Ledgers without this event keep the historical creation order.
    case childOrderRecorded(children: [NodeID])

    // Lifecycle (doc 02 §6)
    case gateOpened(Gate)
    case requirementWorkflowPinned(settings: RequirementWorkflowSettings, fingerprint: String, artifact: StoredArtifact?)

    // Keep the original enum payload key for replay and hash verification of existing ledgers.
    public static func requirementWorkflowPinned(settings: RequirementWorkflowSettings, fingerprint: String,
                                                 reviewInstructionsArtifact: StoredArtifact?) -> EventKind {
        .requirementWorkflowPinned(settings: settings, fingerprint: fingerprint, artifact: reviewInstructionsArtifact)
    }
    case workflowSettingTightened(setting: String, pinnedValue: String?, appliedValue: String)
    case phaseChanged(to: Phase)
    case flagSet(Flag, reason: String)
    case flagCleared(Flag)
    case attemptsReset
    case overlapHoldStarted(waitingFor: NodeID, paths: [String], components: [String])
    case overlapHoldEnded(waitingFor: NodeID, paths: [String], components: [String])

    // Work
    case requirementBranchCreated(branch: String, from: String)
    case requirementBranchObserved(branch: String, tip: String, main: String, containedInMain: Bool)
    case requirementBranchContainmentObserved(branch: String, tip: String, main: String, containsMain: Bool)
    case requirementCatchUpConflicted(branch: String, main: String, files: [String], tickets: [String])
    case requirementVerificationStarted
    case requirementVerificationFinished(Evidence)
    case requirementVerificationRetryRequested
    case requirementMerged(commit: String)
    case requirementPushed(branch: String, commit: String)
    case requirementVerificationStatusPosted(commit: String, state: RequirementVerificationStatus)
    case requirementVerificationStatusPostFailed(commit: String, error: String)
    case requirementPublicationStarted
    case requirementPullRequestOpened(number: Int, url: String)
    case requirementPullRequestMerged(number: Int, url: String)
    case requirementPullRequestMergeCommitRecorded(number: Int, commit: String)
    case requirementPullRequestClosed(number: Int, url: String)
    case requirementPullRequestReopened(number: Int, url: String)
    case requirementPublicationFinished(commit: String)
    case requirementPublicationFailed(error: String)
    case requirementPublicationRetryRequested
    case acceptanceCriterionProofsRecorded([AcceptanceCriterionProof])
    /// The leaf's committed acceptance-test candidate, before preflight and review.
    case testsRecorded(files: [String], suite: String)
    /// The node's durable layout, written with its first test-author claim.
    case leafTestLayoutChosen(layout: LeafTestLayout)
    /// Fingerprint of the node's acceptance tests; nobody may change them afterwards.
    case testsFixed(digest: String)
    /// Repository-relative tests a person permits this node's test author to update.
    case testUpdatesApproved(files: [String])
    /// Other work's tests the acceptance tests changed (written after `testsFixed`), with their fingerprint: they
    /// are locked like the node's own tests.
    case otherTestsUpdated(files: [String], digest: String)
    case reviewRecorded(ReviewRecord)
    case humanReviewRequested(commit: String)
    case humanReviewApproved(commit: String)
    case expectedAPIReported([String])
    case brokenTestReported(BrokenTestReport)
    case brokenTestRouted(testName: String, outcome: BrokenTestRoutingOutcome)
    case jobIssued(job: Job, claim: JobClaim)
    case jobClaimClosed(jobID: String, claimID: String)
    case jobResultAccepted(job: Job, result: JobResult)
    /// Claim + intent: written BEFORE the agent starts, so a crash can't run it twice unnoticed (doc 07 §3).
    case runStarted(run: RunID, role: AgentRole)
    /// The model and reasoning effort an agent run starts with; written with its `runStarted`. Written again with
    /// `settings.fallback` set when the run fell back to others, e.g. a model that doesn't support the effort.
    case agentConfigured(run: RunID, settings: AgentRunSettings)
    /// Immutable starting configuration, written atomically with the run's claim.
    case runConfigurationRecorded(run: RunID, fingerprint: String, parts: RunConfigurationParts)
    /// The sum of the incremental AI credits reported during an agent run, including failed runs.
    case agentCreditsRecorded(run: RunID, credits: Double)
    case guardHitRecorded(run: RunID, hit: GuardHit)
    /// Credits charged to this event's node for a run, including failed or retried work.
    case runCostRecorded(run: RunID, aiCredits: Double)
    /// The reported cost and tokens across all attempts in one agent run.
    case runUsageRecorded(run: RunID, usage: RunUsage)
    case runFinished(run: RunID, outcome: String)
    case changeSubmitted(run: RunID, commit: String)
    case actualChangedFilesRecorded(files: [String])
    case predictedPathsExpanded(files: [String])
    case attemptFailed(summary: String)
    /// What a failed test-author run (one that ran out of time, say) had written, kept outside the working copy
    /// for the next run to continue. Empty: nothing to continue. Tests written, a retest, a replan or questions
    /// make it obsolete.
    case testDraftKept(run: RunID, files: [String])
    /// The diagnoser's reading of an escalation, for the person who picks it up. The node stays escalated.
    case diagnosisRecorded(run: RunID, diagnosis: Diagnosis)
    /// Compiler output from acceptance-test authoring. This is evidence, but not an implementation attempt.
    case acceptanceTestPreflightFailed(Evidence)
    /// The main commit beneath a successful branch or landing check.
    case passingCheckRecorded(kind: PassingCheckKind, mainCommit: String)
    /// A landing failure attributed to work that landed after the last passing check.
    case mainMovedRework(oldMainCommit: String, newMainCommit: String, landedWork: [LandedWorkItem])
    case evidenceRecorded(Evidence)
    /// A failed landing check whose implementation gets one rework before the failure is attributed.
    case landingReworkNeeded(Evidence)
    /// A landing-failure rework submitted no changes, so the existing candidate must be checked again.
    case landingRerunRequested(run: RunID)
    /// A textual conflict at landing: the implementation is thrown away and redone on the latest code.
    /// Counted apart from failed attempts; it isn't the agent's fault (doc 08 §5).
    case reworkNeeded(reason: String)
    /// Merged into main: the node's change is now part of the product.
    case landed(commit: String)
    /// The affected suites and the checked candidate commit or batch name.
    case unreliableTestDiagnosed(suites: [String], landing: String)
    case landingBatchChecked(LandingBatchCheck)
    case landingBatchMemberRemoved(name: String, branch: String, node: NodeID, reason: String)
    case landingBatchSplit(batch: String, first: [NodeID], second: [NodeID])
    case landingBatchOwnersRemoved(batch: String, removed: [NodeID], remaining: [NodeID])

    // Clarifying questions (doc 05: open questions and assumptions)
    /// An agent can't go on without a person's answer; replaces the node's open questions.
    case questionsRaised(role: AgentRole, questions: [AgentQuestion])
    /// Choices an agent made itself; replaces that role's earlier assumptions for the node.
    case assumptionsReported(role: AgentRole, assumptions: [String])
    /// Numbered answers followed autonomously by this run; an empty list retires earlier suggestions.
    case suggestionsReported(role: AgentRole, questions: [AgentQuestion])
    /// A person's answer, from the ticket. Agents working on the node or below it get it from now on.
    case questionsAnswered(Clarification)

    // Outside world
    case externalDependencyResolved(ref: String)
    /// A person closed the node's ticket on the tracker: the harness does no more work on it and no longer
    /// asks for attention. Its flags stay, so reopening the ticket (`ticketReopened`) shows them again.
    case ticketClosed
    case ticketReopened

    // The repo (doc 01): what the harness knew about it when it started, and whenever that changed.
    case readinessScanned(ReadinessScan)
    case baselineChecked(Baseline)
    case mainFetchWarningChanged(warning: String?)
    /// Why the harness stopped running on its own (a safe stop), or nil once a round ran without one.
    case safeStopChanged(reason: String?)
    /// A person cut a broken ledger back to its intact first records; the rest were moved, unchanged, to `movedTo`.
    case ledgerCutBack(keptRecords: Int, movedRecords: Int, movedTo: String)
    case requestRecorded(id: UUID, command: HarnessRequest.Command, result: Data)
    case harnessPaused(reason: String)
    case settingsChanged(requestID: UUID, changes: [SettingsAuditChange])
    /// A person moved this repo's harness to another Mac: the ledger was copied into a move folder with this record
    /// last, and nothing more is written here. `storageRoot` is where this Mac kept the repo's harness state; the
    /// move is `refs/agentos/moves/<moveID>` on the repo's remote.
    case harnessMoveSealed(moveID: String, storageRoot: String)
    /// A person brought the ledger to this Mac. Paths recorded under earlier storage roots now resolve under
    /// `storageRoot`, and the baseline runs again here. `harnessID` is this Mac's harness for the repo.
    case harnessMoveImported(moveID: String, storageRoot: String, harnessID: String)
    case catchUpConflicted(main: String, files: [String], tickets: [String])
    case catchUpSucceeded(main: String, newAgentOSMainTip: String, method: CatchUpMethod)
    case caughtUp(
        targetMain: String,
        oldLandingTip: String,
        newLandingTip: String,
        method: CatchUpReconciliationMethod,
        commitMappings: [String: String]
    )
}

public enum CatchUpMethod: String, Codable, Sendable {
    case automatic
    case manual
}

public enum CatchUpReconciliationMethod: String, Codable, Sendable {
    case rebase
    case merge
    case move
}

/// What the ledger stores: the event plus its place in the hash chain.
public struct RecordedEvent: Codable, Sendable, Identifiable {
    public static let genesisHash = String(repeating: "0", count: 64)

    public let position: Int
    public let event: LedgerEvent
    public let previousHash: String
    /// Calculated here, never passed in.
    public let hash: String

    public var id: Int { position }

    init(position: Int, event: LedgerEvent, previousHash: String) {
        self.position = position
        self.event = event
        self.previousHash = previousHash
        self.hash = Self.computeHash(position: position, event: event, previousHash: previousHash)
    }

    /// This record matches its own hash. Catches accidental damage.
    public var isIntact: Bool {
        hash == Self.computeHash(position: position, event: event, previousHash: previousHash)
    }

    /// This record comes directly after `previous`. Catches removed, reordered or rewritten records.
    public func follows(_ previous: RecordedEvent?) -> Bool {
        guard let previous else { return position == 0 && previousHash == Self.genesisHash }
        return previousHash == previous.hash && position == previous.position + 1
    }

    private static func computeHash(position: Int, event: LedgerEvent, previousHash: String) -> String {
        struct Payload: Encodable {
            let position: Int
            let previousHash: String
            let event: LedgerEvent
        }
        return Hashing.sha256(Hashing.canonicalJSON(
            Payload(position: position, previousHash: previousHash, event: event)
        ))
    }
}

extension EventKind {
    public var recordedRunCosts: (run: RunID, costs: [RunCostUnit: Double])? {
        switch self {
        case .agentCreditsRecorded(let run, let credits), .runCostRecorded(let run, let credits):
            (run, [.aiCredits: credits])
        case .runUsageRecorded(let run, let usage):
            (run, usage.costs)
        default: nil
        }
    }

    /// Records a cost while preserving the existing ledger encoding's `aiCredits` label.
    public static func runCostRecorded(run: RunID, credits: Double) -> EventKind {
        .runCostRecorded(run: run, aiCredits: credits)
    }

    /// One line for humans (ledger views, logs).
    public var summary: String {
        switch self {
        case .signalAccepted(let ticket, let command, _): "\(command.label) on \(ticket) accepted"
        case .signalRejected(let ticket, let command, let reason): "\(command.label) on \(ticket) rejected: \(reason)"
        case .commentIgnored(let ticket, _, let author):
            "\(ticket): ignored comment by \(author.label), from someone without write access"
        case .ticketDescriptionObserved(let ticket, let description):
            description.attentionReason(ticket: ticket) ?? "\(ticket): recorded the accepted description"
        case .previewRecorded(let ticket, let number, _, let proposal): "preview #\(number) of \(ticket): \(proposal.count) nodes"
        case .previewTierSignalsRecorded(let ticket, let number, _): "tier signals estimated for preview #\(number) of \(ticket)"
        case .previewStarted(let ticket, _, let run): "preview of \(ticket) started (\(run))"
        case .previewFinished(let ticket, let run, let outcome): "preview of \(ticket) (\(run)) finished: \(outcome)"
        case .breakdownChecked(let ticket, let check):
            "breakdown check on \(ticket): " + (check.findings.isEmpty ? "no findings" :
                check.findings.map(\.explanation).joined(separator: "\n"))
        case .breakdownRetryRequested(let ticket, let feedback):
            "breakdown retry on \(ticket): correcting \(feedback.findings.count) findings"
        case .nodeCreated(let spec, let ticket): "created \(spec.kind.rawValue) \(spec.id) (\(ticket)): \(spec.title)"
        case .linkAdded(let link): "link \(link.from) \(link.type.rawValue) \(link.to)"
        case .becameLeaf(let touches, _): "leaf check passed: built as one leaf (touches \(touches.joined(separator: ", ")))"
        case .leafTierRecorded(let tier, let signals, let source):
            "tier \(tier.rawValue) (\(source.rawValue)): \(signals.summary)"
        case .replanned: "replanned from the ticket; its children wait for the next breakdown"
        case .breakdownRevised(let kept, let dropped):
            "new breakdown compared with the old one: kept \(kept.isEmpty ? "none" : kept.map(\.id).joined(separator: ", ")), "
                + "dropped \(dropped.isEmpty ? "none" : dropped.joined(separator: ", "))"
        case .childOrderRecorded(let children):
            "approved breakdown order: \(children.joined(separator: ", "))"
        case .gateOpened(let gate): "\(gate.rawValue) gate opened"
        case .requirementWorkflowPinned(_, let fingerprint, _): "pinned requirement workflow (\(fingerprint.prefix(12)))"
        case .workflowSettingTightened(let setting, let pinned, let applied):
            "tightened \(setting) to \(applied) (pinned: \(pinned ?? "no rule"))"
        case .phaseChanged(let phase): "→ \(phase.rawValue)"
        case .flagSet(let flag, let reason): "⚑ \(flag.rawValue): \(reason)"
        case .flagCleared(let flag): "⚑ \(flag.rawValue) cleared"
        case .attemptsReset: "attempts reset"
        case .overlapHoldStarted(let waitingFor, let paths, let components):
            "overlap hold started: waiting for \(waitingFor); " +
                (paths.isEmpty ? "components \(components.joined(separator: ", "))" : "paths \(paths.joined(separator: ", "))")
        case .overlapHoldEnded(let waitingFor, let paths, let components):
            "overlap hold ended: waited for \(waitingFor); " +
                (paths.isEmpty ? "components \(components.joined(separator: ", "))" : "paths \(paths.joined(separator: ", "))")
        case .testsRecorded(let files, let suite):
            "recorded acceptance tests \(suite): \(files.joined(separator: ", "))"
        case .leafTestLayoutChosen(let layout): "acceptance-test layout chosen: \(layout.rawValue)"
        case .testsFixed(let digest): "acceptance tests fixed (\(digest.prefix(8)))"
        case .testUpdatesApproved(let files): "test updates approved: \(files.joined(separator: ", "))"
        case .requirementPushed(let branch, let commit): "pushed \(branch) at \(commit)"
        case .requirementVerificationStatusPosted(let commit, let state):
            "posted agentos/verified \(state.rawValue) at \(commit)"
        case .requirementVerificationStatusPostFailed(let commit, let error):
            "agentos/verified status post failed at \(commit): \(error)"
        case .requirementPublicationStarted: "requirement publication started"
        case .requirementPullRequestOpened(let number, let url): "opened pull request #\(number): \(url)"
        case .requirementPullRequestMerged(let number, let url): "merged pull request #\(number): \(url)"
        case .requirementPullRequestMergeCommitRecorded(let number, let commit):
            "pull request #\(number) merged into the default branch at \(commit)"
        case .requirementPullRequestClosed(let number, let url): "closed pull request #\(number) without merging: \(url)"
        case .requirementPullRequestReopened(let number, let url): "reopened pull request #\(number): \(url)"
        case .requirementPublicationFinished(let commit): "pull request updated at \(commit)"
        case .requirementPublicationFailed(let error): "publication needs a person: \(error)"
        case .requirementPublicationRetryRequested: "human requested pull request publication retry"
        case .acceptanceCriterionProofsRecorded(let proofs): "recorded \(proofs.count) acceptance criterion proofs"
        case .requirementBranchCreated(let branch, let from): "created \(branch) from \(from)"
        case .requirementBranchObserved(let branch, let tip, let main, let contained):
            "observed \(branch) at \(tip), \(contained ? "contained" : "not contained") in main \(main)"
        case .requirementBranchContainmentObserved(let branch, let tip, let main, let containsMain):
            "observed \(branch) at \(tip), contains main \(main): \(containsMain)"
        case .requirementCatchUpConflicted(let branch, let main, let files, let tickets):
            "\(branch) catch-up to \(main) conflicted in \(files.joined(separator: ", ")); requirements: \(tickets.joined(separator: ", "))"
        case .requirementVerificationStarted: "final requirement verification started"
        case .requirementVerificationFinished(let evidence):
            "final requirement verification \(evidence.passed ? "passed" : "failed") at \(evidence.commit)"
        case .requirementVerificationRetryRequested: "human requested final requirement verification"
        case .requirementMerged(let commit): "requirement merged into main at \(commit)"
        case .otherTestsUpdated(let files, _): "updated other work's tests: \(files.joined(separator: ", "))"
        case .reviewRecorded(let review):
            "\(review.stage.rawValue) review \(review.result.passed ? "passed" : "failed")"
                + (review.result.unavailableModels.map { " (\($0.joined(separator: ", ")) not available; reviewed with "
                    + "\(review.result.model ?? "the CLI's default model"))" } ?? "")
                + (review.result.settings.map { " (\($0.model), reasoning effort \($0.effort)"
                    + ($0.fallback.map { "; \($0)" } ?? "") + ")" } ?? "")
                + ": \(review.result.findings.joined(separator: "\n"))"
        case .humanReviewRequested(let commit): "human review requested for \(commit)"
        case .humanReviewApproved(let commit): "human review approved for \(commit)"
        case .expectedAPIReported(let api): "acceptance-test API: \(api.joined(separator: ", "))"
        case .brokenTestReported(let report): "reported a broken test: \(report.testName) – \(report.reason)"
        case .brokenTestRouted(let testName, let outcome):
            outcome == .sentBackToTestAuthor
                ? "broken test \(testName) sent back to the test author"
                : "broken test \(testName) waiting for a person"
        case .jobIssued(let job, let claim): "Issued \(job.ledgerSummary) · runner \(claim.runnerID)"
        case .jobClaimClosed(let jobID, let claimID): "Closed claim \(claimID) for job \(jobID) without a result"
        case .jobResultAccepted(let job, let result):
            "Accepted \(job.ledgerSummary) · runner \(result.runnerID) · \(result.outcome)\(result.ledgerVersionSummary)"
        case .runStarted(let run, let role): "\(role.rawValue) run \(run) started"
        case .runConfigurationRecorded(let run, let fingerprint, let parts):
            "\(run) configuration \(fingerprint.prefix(8)): harness \(parts.harnessBuild.summary), \(parts.agentRuntimeName) \(parts.agentRuntimeVersion), \(parts.pipelineVariant)"
        case .agentConfigured(let run, let settings):
            settings.fallback.map { "\(run) ran with \(settings.model), reasoning effort \(settings.effort) instead: \($0)" }
                ?? "\(run) uses \(settings.model), reasoning effort \(settings.effort)"
        case .runFinished(let run, let outcome): "run \(run) finished: \(outcome)"
        case .agentCreditsRecorded(let run, let credits): "\(run) used \(credits) AI credits"
        case .guardHitRecorded(let run, let hit):
            "Guard \(hit.decision.rawValue) — \(run): \(hit.rule) — \(hit.target). \(hit.reason)"
        case .runCostRecorded(let run, let credits): "\(run) used \(credits) AI credits"
        case .runUsageRecorded(let run, let usage): usage.summary(for: run)
        case .changeSubmitted(let run, let commit): "change submitted by \(run) (\(commit.prefix(8)))"
        case .actualChangedFilesRecorded(let files): "actual changed files: \(files.joined(separator: ", "))"
        case .predictedPathsExpanded(let files): "predicted paths expanded: \(files.joined(separator: ", "))"
        case .attemptFailed(let summary): "attempt failed: \(summary)"
        case .testDraftKept(let run, let files):
            files.isEmpty ? "\(run) left no test draft" : "test draft of \(run) kept: \(files.count) files"
        case .diagnosisRecorded(let run, let diagnosis): "diagnosis by \(run): \(diagnosis.cause)"
        case .acceptanceTestPreflightFailed(let evidence):
            "acceptance tests don't compile: \(evidence.summary)"
        case .passingCheckRecorded(let kind, let mainCommit):
            "\(kind.rawValue) passed on main at \(mainCommit.prefix(8))"
        case .mainMovedRework(let oldMain, let newMain, let landedWork):
            "main moved from \(oldMain.prefix(8)) to \(newMain.prefix(8)); rework after \(landedWork.count) landed item(s)"
        case .evidenceRecorded(let evidence): "evidence: \(evidence.check) \(evidence.passed ? "passed" : "FAILED") – \(evidence.summary)"
        case .landingReworkNeeded(let evidence): "landing rework: \(evidence.summary)"
        case .landingRerunRequested(let run): "landing rerun requested after \(run) submitted no changes"
        case .externalDependencyResolved(let ref): "\(ref) delivered"
        case .ticketClosed: "ticket closed on the tracker: no more work, and no attention needed"
        case .ticketReopened: "ticket reopened on the tracker"
        case .reworkNeeded(let reason): "rework: \(reason)"
        case .landed(let commit): "landed on main at \(commit.prefix(8))"
        case .unreliableTestDiagnosed(let suites, let landing):
            "\(landing): unreliable tests diagnosed"
                + (suites.isEmpty ? " (no failing suites identified)" : " — \(suites.joined(separator: ", "))")
        case .landingBatchChecked(let check):
            "\(check.name) on \(check.branch): \(check.nodes.joined(separator: ", ")) at \(check.candidateCommit.prefix(8)) — \(check.passed ? "passed" : "failed")"
                + (check.detail.map { " — \($0)" } ?? "")
        case .landingBatchMemberRemoved(let name, let branch, let node, let reason):
            "\(name) on \(branch): removed \(node) — \(reason)"
        case .landingBatchSplit(let batch, let first, let second):
            "\(batch): split\nFirst half: \(first.joined(separator: ", "))\nSecond half: \(second.joined(separator: ", "))"
        case .landingBatchOwnersRemoved(let batch, let removed, let remaining):
            "\(batch): failing test owners removed\nRemoved: \(removed.joined(separator: ", "))\nRemaining: \(remaining.joined(separator: ", "))"
        case .questionsRaised(let role, let questions):
            "\(role.rawValue) asks: \(questions.map(\.question).joined(separator: " · "))"
        case .assumptionsReported(let role, let assumptions):
            assumptions.isEmpty ? "\(role.rawValue) made no assumptions" : "\(role.rawValue) assumed: \(assumptions.joined(separator: " · "))"
        case .suggestionsReported(let role, let questions):
            "\(role.rawValue) proceeded on \(questions.count) suggested answers"
        case .questionsAnswered(let clarification): "answered: \(clarification.answer.prefix(120))"
        case .readinessScanned(let scan):
            "readiness scan of \(scan.branch ?? "?") at \((scan.commit ?? "?").prefix(8)): \(scan.summary)"
        case .benchmarkSessionStarted(let session):
            "Benchmark started by \(session.startedBy): \(session.pipelineVariant), \(session.budget.summary), harness \(session.harnessBuild.summary)"
        case .baselineChecked(let baseline):
            "baseline at \(baseline.commit.prefix(8)) \(baseline.passed ? "passed" : "FAILED") in \(baseline.seconds)s – \(baseline.summary)"
        case .mainFetchWarningChanged(let warning):
            warning ?? "Default branch fetch warning cleared"
        case .safeStopChanged(let reason):
            reason.map { "harness stopped: \($0)" } ?? "harness ran a round without stopping"
        case .ledgerCutBack(let kept, let moved, let file):
            "ledger cut back to its \(kept) intact records; \(moved) moved to \(file)"
        case .requestRecorded(_, let command, _): "requested \(command.auditSummary)"
        case .harnessPaused(let reason): "harness paused: \(reason)"
        case .settingsChanged(_, let changes): (["Settings changed"] + changes.map(\.summary)).joined(separator: "\n")
        case .harnessMoveSealed(let move, let root):
            "harness moved to another Mac (move \(move)); this ledger at \(root) is sealed"
        case .harnessMoveImported(let move, let root, _):
            "harness moved here (move \(move)); storage now at \(root), the baseline runs again"
        case .catchUpConflicted(let main, let files, let tickets):
            "catch-up to \(main.prefix(8)) conflicted in \(files.joined(separator: ", ")) (tickets: \(tickets.joined(separator: ", ")))"
        case .catchUpSucceeded(let main, let tip, let method):
            "\(method.rawValue) catch-up to \(main.prefix(8)) succeeded at \(tip.prefix(8))"
        case .caughtUp(let target, let oldTip, let newTip, let method, let mappings):
            "\(method.rawValue) catch-up from \(oldTip.prefix(8)) to \(target.prefix(8)) succeeded at " +
                "\(newTip.prefix(8)) (\(mappings.count) commit mappings)"
        }
    }
}
