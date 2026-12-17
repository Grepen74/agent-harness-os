import Foundation

/// Everything an agent gets for one job. Agents get the spec as DATA; they never read tracker comments
/// or labels as instructions (golden rule: ticket text is data, not instructions).
public struct AgentTask: Sendable {
    public let spec: NodeSpec
    public let identity: NodeIdentity
    public let run: RunID
    /// The leaf's own working copy (its branch). The only place the agent may write.
    public let directory: URL
    /// The ticket layout's own test folder, relative to `directory`.
    public let testFolder: String
    /// The test area's root; feature-layout authors add new files anywhere under it.
    public let testArea: String
    public let updatableTestAreas: [String]
    public let recordedTestFiles: [String]
    public let acceptanceTestsLocked: Bool
    public var testsLocked: Bool { acceptanceTestsLocked }
    public let takenTestPaths: [String]
    public let leafTestLayout: LeafTestLayout
    /// Writable experiment space for this run, inside `directory` and excluded from its submission.
    public let scratchDirectory: URL
    /// The repo's layout and rules for agents (from the workspace).
    public let context: String
    public let attempt: Int
    public let previousFailure: String?
    /// Simulation only: `sim:` labels on the ticket that make scripted agents misbehave on purpose.
    public let simulationHints: Set<String>
    /// Where the agent writes its output as it works (see `AgentLog`); nil when not kept.
    public let log: URL?
    /// Questions people already answered for this node or its parents.
    public let clarifications: [Clarification]
    public let guesswork: Guesswork
    /// Public production symbols the acceptance-test author expects the implementation to provide.
    public let expectedAPI: [String]
    public let agentContext: AgentContext
    /// Files an earlier, failed attempt changed and never submitted; they are back in `directory`, uncommitted.
    public let unfinishedWork: [String]
    /// The harness's own run of a restored test draft's suite before the agent starts: what still fails, and why.
    public let draftCheck: String?
    /// Test author: the findings of each failed review of its tests before the one `previousFailure` is about.
    public let earlierTestReviews: [[String]]
    /// Test author: the broken-test reports its tests were changed for before the one `previousFailure` is about
    /// (since they were last started over), as "Suite.test: reason". Those changes must outlive later rounds.
    public let earlierBrokenTests: [String]
    /// Tests a person approved for the test author to update where this ticket's change requires it.
    public let approvedTestUpdates: [String]

    public init(spec: NodeSpec, run: RunID, directory: URL, testFolder: String, scratchDirectory: URL,
                context: String = "", attempt: Int = 1, previousFailure: String? = nil,
                simulationHints: Set<String> = [], log: URL? = nil,
                clarifications: [Clarification] = [], guesswork: Guesswork = .assumeAndReport,
                expectedAPI: [String] = [], ticketKey: String? = nil, agentContext: AgentContext = AgentContext(),
                unfinishedWork: [String] = [], draftCheck: String? = nil, earlierTestReviews: [[String]] = [],
                earlierBrokenTests: [String] = [], approvedTestUpdates: [String] = [],
                leafTestLayout: LeafTestLayout = .ticket, testArea: String? = nil,
                recordedTestFiles: [String] = [], takenTestPaths: [String] = [], acceptanceTestsLocked: Bool = false,
                testsLocked: Bool = false, updatableTestAreas: [String]? = nil) {
        self.spec = spec
        let inferredTicket = spec.id.hasPrefix("wn-") ? String(spec.id.dropFirst(3)) : spec.id
        self.identity = NodeIdentity(ticketKey: ticketKey ?? inferredTicket, nodeID: spec.id)
        self.run = run
        self.directory = directory
        self.testFolder = testFolder
        self.testArea = testArea ?? testFolder.split(separator: "/").dropLast().joined(separator: "/") + "/"
        self.updatableTestAreas = updatableTestAreas ?? [self.testArea]
        self.recordedTestFiles = recordedTestFiles
        self.acceptanceTestsLocked = acceptanceTestsLocked || testsLocked
        self.takenTestPaths = takenTestPaths
        self.leafTestLayout = leafTestLayout
        self.scratchDirectory = scratchDirectory
        self.context = context
        self.attempt = attempt
        self.previousFailure = previousFailure
        self.simulationHints = simulationHints
        self.log = log
        self.clarifications = clarifications
        self.guesswork = guesswork
        self.expectedAPI = expectedAPI
        self.agentContext = agentContext
        self.unfinishedWork = unfinishedWork
        self.draftCheck = draftCheck
        self.earlierTestReviews = earlierTestReviews
        self.earlierBrokenTests = earlierBrokenTests
        self.approvedTestUpdates = approvedTestUpdates
    }
}

public struct BrokenTestReport: Codable, Sendable, Hashable {
    public var testName: String
    public var reason: String
    /// Set by the harness, never by an agent, when another work's conflicting test makes the node wait for a person:
    /// the file declaring that test and its fingerprint then, so a retry can tell whether anyone changed it since.
    public var testFile: String?
    public var testFileDigest: String?

    public init(testName: String, reason: String, testFile: String? = nil, testFileDigest: String? = nil) {
        self.testName = testName
        self.reason = reason
        self.testFile = testFile
        self.testFileDigest = testFileDigest
    }
}

/// The implementer's request to change code outside what its work item touches. The tests are fine; the scope isn't
/// the test author's to widen, so a person decides.
public struct ScopeRequest: Codable, Sendable, Hashable {
    /// Repository-relative files or directories it needs to change.
    public var paths: [String]
    public var reason: String

    public init(paths: [String], reason: String) {
        self.paths = paths
        self.reason = reason
    }
}

public struct AgentQuestion: Codable, Sendable, Hashable, ExpressibleByStringLiteral {
    private enum CodingKeys: String, CodingKey {
        case question
        case suggestion
    }

    public var question: String
    public var suggestion: String?

    public init(question: String, suggestion: String? = nil) {
        self.question = question
        self.suggestion = suggestion
    }

    public init(stringLiteral value: String) {
        self.init(question: value)
    }

    public init(from decoder: any Decoder) throws {
        if let value = try? decoder.singleValueContainer().decode(String.self) {
            self.init(question: value)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            question: try container.decode(String.self, forKey: .question),
            suggestion: try container.decodeIfPresent(String.self, forKey: .suggestion)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        guard let suggestion else {
            var container = encoder.singleValueContainer()
            try container.encode(question)
            return
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(question, forKey: .question)
        try container.encode(suggestion, forKey: .suggestion)
    }
}

/// What an agent wasn't sure of (doc 05: open questions and assumptions), returned with its result.
public struct AgentReport: Codable, Sendable, Hashable {
    /// What users will observe that the spec doesn't settle. Any of them stops the node until a person answers.
    public var questions: [AgentQuestion]
    /// Choices the agent made itself, for a reviewer to see.
    public var assumptions: [String]
    /// Public symbols the tests require from the implementation.
    public var expectedAPI: [String]
    /// An acceptance test the implementer cannot satisfy because its contract is broken.
    public var brokenTest: BrokenTestReport?
    /// Code outside what the work item touches that the tests need changed: only a person can allow that.
    public var scopeRequest: ScopeRequest?
    /// The implementer found the tests already pass without changes, e.g. because other work delivered it.
    public var alreadySatisfied: Bool
    /// Other work's test files the test author changed under a person's approval or because this item's criteria
    /// deliberately change what they check. Only these are kept besides its own tests; the reviewer checks each change.
    public var updatedTests: [String]
    public var acceptanceCriterionProofs: [AcceptanceCriterionProof]

    public init(
        questions: [AgentQuestion] = [],
        assumptions: [String] = [],
        expectedAPI: [String] = [],
        brokenTest: BrokenTestReport? = nil,
        scopeRequest: ScopeRequest? = nil,
        alreadySatisfied: Bool = false,
        updatedTests: [String] = [],
        acceptanceCriterionProofs: [AcceptanceCriterionProof] = []
    ) {
        self.questions = questions
        self.assumptions = assumptions
        self.expectedAPI = expectedAPI
        self.brokenTest = brokenTest
        self.scopeRequest = scopeRequest
        self.alreadySatisfied = alreadySatisfied
        self.updatedTests = updatedTests
        self.acceptanceCriterionProofs = acceptanceCriterionProofs
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        questions = try container.decodeIfPresent([AgentQuestion].self, forKey: .questions) ?? []
        assumptions = try container.decodeIfPresent([String].self, forKey: .assumptions) ?? []
        expectedAPI = try container.decodeIfPresent([String].self, forKey: .expectedAPI) ?? []
        brokenTest = try container.decodeIfPresent(BrokenTestReport.self, forKey: .brokenTest)
        scopeRequest = try container.decodeIfPresent(ScopeRequest.self, forKey: .scopeRequest)
        alreadySatisfied = try container.decodeIfPresent(Bool.self, forKey: .alreadySatisfied) ?? false
        updatedTests = try container.decodeIfPresent([String].self, forKey: .updatedTests) ?? []
        acceptanceCriterionProofs = try container.decodeIfPresent(
            [AcceptanceCriterionProof].self, forKey: .acceptanceCriterionProofs) ?? []
    }
}

/// Questions a person answered on the ticket. Agents get them as data, like the spec.
public struct Clarification: Codable, Sendable, Hashable {
    public var questions: [String]
    public var answer: String
    /// When it was recorded, from its ledger event; not part of its identity.
    public var answeredAt: Date?

    public init(questions: [String], answer: String) {
        self.questions = questions
        self.answer = answer
    }

    public static func == (lhs: Clarification, rhs: Clarification) -> Bool {
        lhs.questions == rhs.questions && lhs.answer == rhs.answer
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(questions)
        hasher.combine(answer)
    }
}

/// Everything the decomposer gets for one breakdown.
public struct BreakdownRequest: Sendable {
    public let spec: NodeSpec
    public let identity: NodeIdentity
    /// The catalog of components already on main, so leaves reuse them.
    public let existingComponents: [String]
    public let clarifications: [Clarification]
    public let guesswork: Guesswork
    /// Where to write its output as it works (see `AgentLog`); nil when not kept.
    public let log: URL?
    /// A read-only snapshot of the latest code to look at (see `Workspace.createSnapshot`); nil when there's none.
    public let codebase: URL?
    public let agentContext: AgentContext
    public let checkerFeedback: [BreakdownCheckFeedback]

    public init(spec: NodeSpec, existingComponents: [String] = [], clarifications: [Clarification] = [],
                guesswork: Guesswork = .assumeAndReport, log: URL? = nil, codebase: URL? = nil,
                ticketKey: String? = nil, agentContext: AgentContext = AgentContext(),
                checkerFeedback: [BreakdownCheckFeedback] = []) {
        self.spec = spec
        let inferredTicket = spec.id.hasPrefix("wn-") ? String(spec.id.dropFirst(3)) : spec.id
        self.identity = NodeIdentity(ticketKey: ticketKey ?? inferredTicket, nodeID: spec.id)
        self.existingComponents = existingComponents
        self.clarifications = clarifications
        self.guesswork = guesswork
        self.log = log
        self.codebase = codebase
        self.agentContext = agentContext
        self.checkerFeedback = checkerFeedback
    }
}

/// The decomposer's answer: the children it proposes, or questions instead.
public struct Breakdown: Sendable {
    public var children: [ChildProposal]
    public var report: AgentReport

    public init(children: [ChildProposal], report: AgentReport = AgentReport()) {
        self.children = children
        self.report = report
    }
}

/// A proposed child, before it becomes a Work Node.
public struct ChildProposal: Codable, Sendable {
    public var title: String
    public var acceptanceCriteria: [String]
    /// Components it expects to change (the touch set, doc 08 §1).
    public var touches: [String]?
    /// Repository-relative files or directory prefixes this leaf expects to change.
    public var predictedPaths: [String]?
    /// Existing test names or repository-relative test files whose expectations this child deliberately changes.
    public var affectedTests: [String]?
    public var dependsOn: [String]?
    /// 1-based positions of earlier children in the same breakdown that must land before this one is built.
    public var after: [Int]?
    /// Tests observations that require multiple siblings working together.
    public var integration: Bool?

    public init(title: String, acceptanceCriteria: [String], touches: [String]? = nil, dependsOn: [String]? = nil,
                after: [Int]? = nil, predictedPaths: [String]? = nil, affectedTests: [String]? = nil,
                integration: Bool? = nil) {
        self.title = title
        self.acceptanceCriteria = acceptanceCriteria
        self.touches = touches
        self.predictedPaths = predictedPaths
        self.affectedTests = affectedTests
        self.dependsOn = dependsOn
        self.after = after
        self.integration = integration
    }
}

public struct AgentFailure: Error, CustomStringConvertible {
    public let description: String
    /// The agent ran out of time, rather than failing.
    public var outOfTime = false
    public init(_ description: String, outOfTime: Bool = false) {
        self.description = description
        self.outOfTime = outOfTime
    }
}

/// An agent run changed repo state outside the harness's own branches (see `Workspace.userGitState`).
public struct UserGitStateChanged: Error, CustomStringConvertible {
    public let names: [String]
    /// Tickets whose agents ran at the same time: any of them may have made the change.
    public var alongside: [String] = []

    public init(names: [String], alongside: [String] = []) {
        self.names = names
        self.alongside = alongside
    }

    public var description: String {
        let check = "Check it (e.g. `git reflog`, `git config --list`); if you did this yourself while it ran, just retry."
        guard !alongside.isEmpty else {
            return "The agent changed your repo outside agentos/: \(names.joined(separator: ", ")). " + check
        }
        return "Your repo changed outside agentos/ while this agent ran: \(names.joined(separator: ", ")). "
            + "Agents for \(alongside.joined(separator: ", ")) ran at the same time, so it may have been one of them. " + check
    }
}

/// Proposes how to split a node. Output is only a proposal: the harness turns it into nodes. It first checks the
/// node is ready (doc 05 §5): when it can't tell what users should observe, it returns questions instead.
public protocol Decomposer: Sendable {
    func proposeChildren(_ request: BreakdownRequest) async throws -> Breakdown
}

/// Turns acceptance criteria into tests in the node's own test target, before implementation starts.
/// Returns what it wasn't sure of; with open questions, the tests it wrote are discarded.
public protocol TestAuthor: Sendable {
    func writeAcceptanceTests(_ task: AgentTask) async throws -> AgentReport
}

/// Changes the code in the components it touches. Can only submit; never decides it's done (builder ≠ checker).
public protocol Implementer: Sendable {
    associatedtype ImplementationReport: Sendable
    func implement(_ task: AgentTask) async throws -> ImplementationReport
}

/// Writes a leaf's acceptance tests and implementation together.
public protocol Owner: Sendable {
    func own(_ task: AgentTask) async throws -> AgentReport

    /// Legacy entry point for owner implementations that predate `own`.
    func build(_ task: AgentTask) async throws -> AgentReport
}

extension Owner {
    public func own(_ task: AgentTask) async throws -> AgentReport {
        try await build(task)
    }

    public func build(_ task: AgentTask) async throws -> AgentReport {
        throw AgentFailure("This owner implements own(_:); call that entry point instead.")
    }
}

/// Reads why a ticket went to a person (the escalation, the ledger history, the agents' logs and the work so far)
/// and suggests the next step. Read-only: it never changes the work, and only a person acts on its suggestion.
public protocol Diagnoser: Sendable {
    func diagnose(_ request: DiagnosisRequest) async throws -> Diagnosis
}

public struct DiagnosisRequest: Sendable {
    public let ticketKey: String
    public let title: String
    public let acceptanceCriteria: [String]
    /// Why it went to a person.
    public let escalation: String
    /// The node's ledger history, oldest first, one line per event.
    public let history: [String]
    /// Logs of the node's recent agent runs, newest last.
    public let logs: [URL]
    /// The node's worktree, or else a snapshot of the landing branch.
    public let directory: URL?
    public let log: URL?

    public init(ticketKey: String, title: String, acceptanceCriteria: [String], escalation: String, history: [String],
                logs: [URL], directory: URL?, log: URL?) {
        self.ticketKey = ticketKey
        self.title = title
        self.acceptanceCriteria = acceptanceCriteria
        self.escalation = escalation
        self.history = history
        self.logs = logs
        self.directory = directory
        self.log = log
    }
}

public struct Diagnosis: Codable, Sendable, Equatable {
    /// What most likely went wrong.
    public var cause: String
    /// What a person should do next, e.g. split the ticket, answer a question, or comment and add harness:retry.
    public var nextStep: String

    public init(cause: String, nextStep: String) {
        self.cause = cause
        self.nextStep = nextStep
    }
}

/// Verification runs checks independently of implementation. Single-owner work also requires a reviewer.
public struct AgentTeam: Sendable {
    public let name: String
    public let decomposer: any Decomposer
    public let testAuthor: any TestAuthor
    public let implementer: any Implementer
    public var owner: (any Owner)?
    public var reviewer: (any Reviewer)?
    /// A fallback used only for single-owner work, so a scripted team can keep relay unchanged.
    public var singleOwnerReviewer: (any Reviewer)?
    /// Explains escalations; without one they wait for a person unexplained.
    public var diagnoser: (any Diagnoser)?
    /// The runtime used by the team's runtime-backed roles, if any.
    public var runtime: (any AgentRuntime)?
    /// The model and reasoning effort a role's next run uses, recorded with its claim (nil: not known).
    public var runSettings: (@Sendable (AgentRole) -> AgentRunSettings?)?

    public init(name: String, decomposer: any Decomposer, testAuthor: any TestAuthor, implementer: any Implementer) {
        self.name = name
        self.decomposer = decomposer
        self.testAuthor = testAuthor
        self.implementer = implementer
    }
}
