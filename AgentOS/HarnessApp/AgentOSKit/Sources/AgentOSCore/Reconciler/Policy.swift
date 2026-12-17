import Foundation

/// How much agents may guess before a person must answer (phase 6). Autonomous planning roles may settle
/// user-visible details using cited repository conventions. Ordered from strictest to loosest:
/// a repo may only choose a stricter level.
public enum Guesswork: String, Codable, Sendable, CaseIterable, Comparable {
    /// Any open question or assumption stops the node.
    case ask
    /// Assumptions are posted on the ticket; a leaf whose work rests on assumptions waits for a person to approve
    /// its build after seeing its acceptance tests, even under `harness:go`.
    case assumeAndReport = "assume-and-report"
    /// Assumptions are posted on the ticket; nothing waits for them.
    case autonomous

    public var title: String {
        switch self {
        case .ask: "ask"
        case .assumeAndReport: "assume and report"
        case .autonomous: "autonomous"
        }
    }

    public static func < (lhs: Guesswork, rhs: Guesswork) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

/// Central rules (doc 01: repos declare, central policy decides). One profile in the mock.
/// Production: policy as code in its own reviewed repo, several profiles, stricter-only overrides.
public struct Policy: Sendable, Equatable {
    public var review = ReviewPolicy()
    public var leafTestLayout: LeafTestLayout = .ticket
    /// Attempts per leaf before a human must look (the Ralph-loop guardrail, doc 02 §7).
    public var maxAttempts = 3
    /// Merge-conflict reworks per leaf before a human (or a smarter planner) should order the work (doc 08 §5).
    public var maxReworks = 3
    /// Test-author and implementer runs on one ticket before a person must look, whatever each run's outcome:
    /// bounds loops no other limit catches (tests and review findings going back and forth, say).
    public var maxAgentRuns = 12
    /// Nodes worked on at the same time in a round: the agents the harness starts, not the sub-agents they use.
    /// Landing is always one at a time.
    public var maxParallelAgents = 1
    public var landingBatchSize = 4
    public var avoidOverlappingWork = true
    public var pullRequests = false
    /// How long the harness waits before it tries again, by itself, work stopped by an infrastructure problem (a
    /// test runner that keeps crashing, tests failing only under load, a broken landing branch): one wait per try
    /// since a person last acted. After the last, the work waits for a person. Empty: only people retry.
    public var infrastructureRetryDelays: [TimeInterval] = [10 * 60, 30 * 60, 90 * 60]
    /// The signals people may use (doc 05 §3). Production: the harness layer sets what each profile may offer
    /// and the repo config may only switch signals off (doc 04 §8); strict profiles leave out `go`.
    public var allowedSignals: Set<HarnessCommand>
    /// Files no leaf may change, e.g. the agents' own instructions (doc 04 §8). Like .gitignore: a pattern
    /// without "/" matches a file name in any folder, a trailing "/" means a folder, `*` is a wildcard.
    public var protectedPaths: [String]
    var tierFloors: [String: LeafTier] = [:]
    public var guesswork: Guesswork
    public var pipeline = AgentPipeline.relay
    var tierPipelines: [LeafTier: LeafPipeline]?

    public func pipeline(for tier: LeafTier?) -> LeafPipeline {
        guard let tier, let tierPipelines else { return pipeline }
        return pipeline == .relay ? .relay : tierPipelines[tier, default: .relay]
    }
    public internal(set) var agentGuard = AgentGuardMode.enforce

    public init(maxAttempts: Int = 3, maxReworks: Int = 3, maxAgentRuns: Int = 12, maxParallelAgents: Int = 1,
                allowedSignals: Set<HarnessCommand> = Set(HarnessCommand.allCases), protectedPaths: [String] = [],
                guesswork: Guesswork = .assumeAndReport, avoidOverlappingWork: Bool = true,
                pullRequests: Bool = false, landingBatchSize: Int = 4) {
        self.maxAttempts = maxAttempts
        self.maxReworks = maxReworks
        self.maxAgentRuns = maxAgentRuns
        self.maxParallelAgents = maxParallelAgents
        self.landingBatchSize = landingBatchSize
        self.avoidOverlappingWork = avoidOverlappingWork
        self.pullRequests = pullRequests
        self.allowedSignals = allowedSignals
        self.protectedPaths = protectedPaths
        self.guesswork = guesswork
    }

    /// What stops a node. Autonomous agents may proceed only when every question has a suggested answer.
    func questions(in report: AgentReport, role: AgentRole? = nil) -> [AgentQuestion] {
        if guesswork == .ask {
            return report.questions + report.assumptions.map { AgentQuestion(question: $0) }
        }
        let citationQuestions: [AgentQuestion]
        if guesswork == .autonomous && (role == .decomposer || role == .testAuthor || role == .owner) {
            citationQuestions = report.assumptions.filter(Self.hasMissingConventionPath).map {
                AgentQuestion(question: "\($0) - Which repository file and symbol or section establishes this convention? " +
                    "Provide '<choice> (follows <path>: <symbol or section>)'.")
            }
        } else {
            citationQuestions = []
        }
        if guesswork == .autonomous,
           !report.questions.isEmpty,
           report.questions.allSatisfy({ $0.suggestion != nil }) {
            return citationQuestions
        }
        return report.questions + citationQuestions
    }

    private static func hasMissingConventionPath(_ assumption: String) -> Bool {
        let claims = assumption.lowercased().components(separatedBy: "(follows")
        return claims.dropFirst().contains { claim in
            guard let end = claim.firstIndex(of: ")"),
                  let colon = claim[..<end].firstIndex(of: ":") else { return true }
            let path = claim[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            let section = claim[claim.index(after: colon)..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            return path.isEmpty || section.isEmpty || path.hasPrefix("/") || path.hasPrefix("~")
                || (!path.contains("/") && !path.contains("."))
                || components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
        }
    }

    /// Explicit assumptions plus suggested answers that autonomous agents are allowed to follow.
    func assumptions(in report: AgentReport) -> [String] {
        guard guesswork == .autonomous,
              !report.questions.isEmpty,
              report.questions.allSatisfy({ $0.suggestion != nil }) else {
            return ownAssumptions(in: report)
        }
        return ownAssumptions(in: report) + report.questions.map(Self.suggestedAnswer)
    }

    /// The agent's assumptions, each once, without those that only restate a suggested answer: agents sometimes
    /// repeat one, and the suggested answers are listed separately.
    func ownAssumptions(in report: AgentReport) -> [String] {
        func key(_ text: String) -> String { text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        var seen = Set(report.questions.flatMap { question in
            question.suggestion.map { [key($0), key(Self.suggestedAnswer(question))] } ?? []
        })
        return report.assumptions.filter { seen.insert(key($0)).inserted }
    }

    private static func suggestedAnswer(_ question: AgentQuestion) -> String {
        "\(question.suggestion ?? "") (suggested answer to: \(question.question))"
    }

    /// The changed files that touch a protected path.
    public func protectedPathViolations(_ files: [String]) -> [String] {
        files.filter { file in protectedPaths.contains { Self.matches(file, $0) } }
    }

    static func matches(_ file: String, _ pattern: String) -> Bool {
        let components = file.split(separator: "/").map(String.init)
        if pattern.hasSuffix("/") {
            let folder = String(pattern.dropLast())
            if folder.contains("/") { return file.hasPrefix(pattern) }
            return components.dropLast().contains { fnmatch(folder, $0, 0) == 0 }
        }
        if pattern.contains("/") { return fnmatch(pattern, file, FNM_PATHNAME) == 0 }
        return components.last.map { fnmatch(pattern, $0, 0) == 0 } ?? false
    }

    func escalationReason(for node: NodeState) -> String? {
        let failures = node.recentFailures
        if failures.count >= 2, failures[failures.count - 1] == failures[failures.count - 2] {
            return "No progress: the same failure twice in a row (\(failures.last!))"
        }
        if node.reworks > maxReworks {
            return "Reworked \(node.reworks) times after merge conflicts: other work keeps landing in the same place"
        }
        if node.failedAttempts >= maxAttempts {
            return "Failed \(node.failedAttempts) times (limit \(maxAttempts)). Last: \(failures.last ?? "unknown")"
        }
        return nil
    }

    /// Definition of Ready (doc 05 §5): what a ticket needs before agents may start on it.
    func readinessProblems(_ ticket: Ticket) -> [String] {
        var problems: [String] = []
        if ticket.title.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("a title") }
        if ticket.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { problems.append("a description (the why)") }
        if ticket.acceptanceCriteria.isEmpty { problems.append("at least one acceptance criterion") }
        return problems
    }
}

extension WorkingState {
    /// A node's status in words people use on its ticket and board. A projection of the
    /// ledger, never the source (doc 03 §5). The phase is the
    /// ledger's own word for where it is in the V; this also says whether it waits for someone.
    public func status(of node: NodeState) -> String {
        if node.spec.parent == nil, node.pullRequestState == .merged { return "Done" }
        if node.spec.parent == nil, node.pullRequestState == .closed { return "Needs input" }
        if node.spec.parent == nil, node.requirementMerged { return "Done" }
        if node.ticketClosed && node.phase != .proven { return "Closed" }
        if node.catchUpConflict != nil { return "Needs human" }
        // Once a person asked for a retry, the harness is on it again: nobody needs to act.
        if node.publicationFailure != nil && !node.publicationRetryPending { return "Needs input" }
        if node.flags[.escalated] != nil { return "Needs human" }
        if node.awaitingHumanReview { return "In review" }
        if node.flags[.needsInput] != nil { return "Needs input" }
        if node.flags[.blocked] != nil { return "Blocked" }
        if node.spec.parent == nil, node.pullRequestState == .open { return "In review" }
        if node.spec.parent == nil, node.requirementVerificationStarted || node.requirementMerged {
            if node.requirementVerificationStarted && node.requirementVerification == nil && node.activeRun != nil {
                return "In progress"
            }
            if node.requirementVerification?.passed != true && !node.requirementMerged { return "Needs input" }
            return node.requirementMerged || node.requirementBranchObservation?.containedInMain == true ? "Done" : "In review"
        }
        if node.spec.parent == nil, let observation = node.requirementBranchObservation {
            let leaves = requirementLeaves(for: node.id)
            if !leaves.isEmpty && leaves.allSatisfy({ $0.phase == .proven }) {
                return observation.containedInMain ? "Done" : "In review"
            }
        }
        // A replanned parent holds its old children until its new breakdown; a proven parent holds nothing.
        if let parent = node.spec.parent.flatMap({ nodes[$0] }), parent.phase != .split, parent.phase != .proven { return "Paused" }
        switch node.phase {
        case .specified:
            // Adopted without any gate only after `harness:replan`: it waits for preview, breakdown or go.
            if node.spec.parent == nil && node.gates.isEmpty { return "Replanned" }
            return node.spec.kind == .composite ? "Breaking down" : "Specifying"
        case .split: return "In progress"
        case .ready: return "Ready"
        case .building: return "In progress"
        case .checking: return "In review"
        case .landing: return "Landing"
        case .proven: return "Done"
        }
    }
}

/// Turns proposals into Work Nodes.
enum Planner {
    static func rootSpec(for ticket: Ticket) -> NodeSpec {
        NodeSpec(
            id: "wn-\(ticket.key)", parent: nil, kind: .composite, title: ticket.title, intent: ticket.description,
            acceptanceCriteria: ticket.acceptanceCriteria, dependsOn: ticket.blockedBy)
    }

    static func childSpecs(parent: NodeSpec, proposals: [ChildProposal]) -> [NodeSpec] {
        // Production: the leaf check (doc 02 §4, doc 08 §1) decides per child whether it needs further
        // breakdown, e.g. because its touch set spans repos or profiles. The mock has one repo and one
        // profile, so every child is a leaf and the tree is two levels deep.
        var specs = proposals.enumerated().map { index, proposal in
            let touches = (proposal.touches ?? []).map { ComponentName.from($0) }
            return NodeSpec(
                id: "\(parent.id).\(index + 1)", parent: parent.id, kind: .leaf, title: proposal.title,
                intent: "Part of \(parent.title)", acceptanceCriteria: proposal.acceptanceCriteria,
                touches: touches.isEmpty ? [ComponentName.from(parent.title, maxWords: 3)] : Array(Set(touches)).sorted(),
                predictedPaths: PredictedPath.normalize(proposal.predictedPaths ?? []),
                affectedTests: (proposal.affectedTests ?? []).filter { !$0.isEmpty },
                dependsOn: proposal.dependsOn ?? [], integration: proposal.integration == true)
        }
        let allTouches = Array(Set(specs.flatMap(\.touches))).sorted()
        for index in specs.indices where specs[index].integration {
            specs[index].touches = allTouches
        }
        for (index, proposal) in proposals.enumerated() {
            // Only earlier siblings, so a breakdown can't wait on itself in a cycle.
            let earlier = Set(proposal.after ?? []).filter { $0 >= 1 && $0 <= index }.sorted()
            if !earlier.isEmpty { specs[index].after = earlier.map { specs[$0 - 1].specHash } }
        }
        return specs
    }

    static func describe(_ specs: [NodeSpec], under title: String, testApprovalNotes: [NodeID: String] = [:]) -> String {
        guard specs.count > 1 else {
            let touches = specs.first.map { " (touches: \($0.touches.joined(separator: ", "))\(pathsDescription($0)))" } ?? ""
            let affectedTests = specs.first.map(affectedTestsDescription) ?? ""
            let approval = specs.first.flatMap { testApprovalNotes[$0.id] } ?? ""
            return "\(title)\n└─ no children: it is a leaf itself\(touches)\(affectedTests)\(approval)"
        }
        let lines = specs.enumerated().map { index, spec in
            let branch = index == specs.count - 1 ? "└─" : "├─"
            let siblings = (spec.after ?? []).compactMap { hash in
                specs.firstIndex { $0.specHash == hash }.map { "child \($0 + 1)" }
            }
            let names = siblings + spec.dependsOn
            let waits = names.isEmpty ? "" : "  (waits for \(names.joined(separator: ", ")))"
            let integration = spec.integration ? "  (integration tests; waiting for all other children)" : ""
            return "\(branch) \(spec.title)\(integration)  touches: \(spec.touches.joined(separator: ", "))\(pathsDescription(spec))\(waits)\(affectedTestsDescription(spec))"
                + (testApprovalNotes[spec.id] ?? "")
        }
        return ([title] + lines).joined(separator: "\n")
    }

    private static func pathsDescription(_ spec: NodeSpec) -> String {
        spec.predictedPaths.isEmpty ? "" : "  paths: \(spec.predictedPaths.joined(separator: ", "))"
    }

    private static func affectedTestsDescription(_ spec: NodeSpec) -> String {
        spec.affectedTests.isEmpty ? "" : "  affected tests: \(spec.affectedTests.joined(separator: ", "))"
    }
}
