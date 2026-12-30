import Foundation

// Core vocabulary from the concept docs (00-overview, doc 02).

public typealias NodeID = String
public typealias RunID = String

/// The canonical human-facing identity of a work node.
public struct NodeIdentity: Sendable, Hashable {
    public let ticketKey: String
    public let nodeID: NodeID

    public init(ticketKey: String, nodeID: NodeID) {
        self.ticketKey = ticketKey
        self.nodeID = nodeID
    }

    public var displayName: String {
        nodeID == "wn-\(ticketKey)" ? ticketKey : "\(ticketKey) (\(nodeID))"
    }
}

/// Who did something. Every ledger event says who is responsible for it.
public enum Participant: Codable, Sendable, Hashable {
    case human(String)
    case benchmark(onBehalfOf: String)
    case agent(run: RunID, role: AgentRole)
    case reconciler
    /// Adapters only report what they observed in another system.
    case adapter(String)

    public var label: String {
        switch self {
        case .human(let name): name
        case .benchmark(let person): "benchmark (on behalf of \(person))"
        case .agent(let run, let role): "\(role.rawValue) agent (\(run))"
        case .reconciler: "reconciler"
        case .adapter(let name): "\(name) adapter"
        }
    }

    public var isHuman: Bool {
        if case .human = self { return true }
        return false
    }

    var canApproveDesignedGates: Bool {
        switch self {
        case .human, .benchmark: true
        default: false
        }
    }
}

public enum AgentRole: String, Codable, Sendable, CaseIterable {
    case decomposer, testAuthor, implementer, verifier
    /// Reads why a ticket went to a person and suggests what to do; never changes the work.
    case diagnoser
    case owner
    case reviewer

    /// For people: "test author" rather than "testAuthor".
    public var title: String { self == .testAuthor ? "test author" : rawValue }

    var countsTowardLeafRunBudget: Bool { self == .testAuthor || self == .implementer || self == .owner }
}

/// Lifecycle phases (doc 02 §6).
/// Omitted in the mock: draft, closed, cancelled, superseded.
public enum Phase: String, Codable, Sendable, CaseIterable {
    /// `checking`: own tests on the leaf's branch. `landing`: in the landing queue (doc 08).
    case specified, split, ready, building, checking, landing, proven
}

/// Flags sit on top of the phase (doc 02 §6).
/// Omitted in the mock: stale (spec changes, doc 02 §9) and paused (doc 05).
public enum Flag: String, Codable, Sendable, CaseIterable {
    case escalated, blocked
    /// Waiting for a person: an agent's open questions, or a review of the tests and assumptions before build.
    case needsInput = "needs input"
}

/// Permissions for one kind of work, opened by a deliberate human signal (doc 05).
public enum Gate: String, Codable, Sendable, CaseIterable {
    case breakdown, build
}

public enum NodeKind: String, Codable, Sendable {
    /// Needs breakdown into children.
    case composite
    /// One atomic change in one repo; may touch several components (doc 08 §1).
    case leaf
    // Separate integration nodes are deferred (doc 02 §5). In one repo, integration is a purpose of a leaf.
}

/// Typed links (doc 02 §2). The mock uses one of the seven types.
public enum LinkType: String, Codable, Sendable {
    case dependsOn = "depends-on"
}

public struct TypedLink: Codable, Sendable, Hashable {
    public let from: NodeID
    public let type: LinkType
    /// A node ID, or an external reference such as "BACKEND-42".
    public let to: String
}

/// The specification part of a Work Node: what, why, how we know it's done, and where.
public struct NodeSpec: Codable, Sendable, Hashable, Identifiable {
    public var id: NodeID
    public var parent: NodeID?
    public var kind: NodeKind
    public var title: String
    public var intent: String
    public var acceptanceCriteria: [String]
    /// The touch set: components (Swift modules in the monorepo) this leaf expects to change (doc 08 §1).
    /// A prediction, not a fence.
    public var touches: [String] = []
    /// Repository-relative files or directory prefixes this leaf expects to change.
    public var predictedPaths: [String] = []
    /// Existing test names or repository-relative test files whose expectations this node deliberately changes.
    public var affectedTests: [String] = []
    /// External items this node needs, e.g. "BACKEND-42" (become `depends-on` links).
    public var dependsOn: [String] = []
    /// A leaf that tests its siblings' combined behaviour and may fix their seams.
    public var integration: Bool = false
    /// Earlier siblings that must be proven before this leaf is built, by spec fingerprint: it survives the
    /// renames that ticket creation and replans give children. Absent in older ledgers.
    public var after: [String]?
    /// Production: a profile name selects checks, reviews and permissions (doc 02 §3).
    public var profile: String = "simple-app"

    /// The spec fingerprint (`spec_hash`). Evidence only counts for the fingerprint it was produced for.
    public var specHash: String {
        let content = [title, intent] + acceptanceCriteria
        if integration {
            struct IntegrationFingerprint: Encodable {
                let content: [String]
                let affectedTests: [String]
                let integration: Bool
            }
            return Hashing.sha256(Hashing.canonicalJSON(
                IntegrationFingerprint(content: content, affectedTests: affectedTests, integration: true)))
        }
        return Hashing.sha256(affectedTests.isEmpty
            ? Hashing.canonicalJSON(content)
            : Hashing.canonicalJSON([content, affectedTests]))
    }

    /// The node's own test target: its acceptance tests belong to the node, not to a component (doc 08 §2).
    public var testTarget: String {
        let name = id.replacingOccurrences(of: "wn-", with: "")
            .map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
        return name + "Tests"
    }
}

/// Proof that something was checked.
public enum FailureClassification: String, Codable, Sendable, Hashable {
    case ownMistake
    case runnerCrash
    case landingInfrastructure
    /// The landing check failed on different tests each time: timing or interference, not this change's mistake.
    case unreliableTests
}

public struct Evidence: Codable, Sendable, Hashable {
    public var check: String
    public var passed: Bool
    public var summary: String
    public var specHash: String
    /// The implementer run whose change was checked.
    public var builtBy: RunID
    /// Must differ from `builtBy`: builder ≠ checker. Enforced by the ledger.
    public var checkedBy: RunID
    /// The full log lives in artifact storage; the ledger keeps only the path and checksum.
    public var artifactPath: String
    public var artifactSHA256: String
    /// The git commit that was checked. One commit pins every component at once, so which versions were
    /// tested together is never ambiguous (doc 08 §2).
    public var commit: String
    /// Why a failed check is attributed to the agent. Older and passing evidence has no classification.
    public var failureClassification: FailureClassification? = nil
    /// More than the one-line summary, for the agent that has to fix it. Older evidence has none.
    public var details: String? = nil
    public var checks: [CheckResult]? = nil
    /// When the ledger recorded it. Set when the working state is derived, never in the recorded event.
    public var recordedAt: Date? = nil
}

/// Requests a human can make through a label (doc 05). Labels are one-time requests.
/// Omitted in the mock: preview with notes, pause, resume, withdraw.
public enum HarnessCommand: String, Codable, Sendable, CaseIterable {
    /// `go` opens the breakdown and build gates in one signal: break down, build and check without stopping.
    /// `replan` re-reads an adopted ticket and starts its breakdown over, as long as nothing below it is built yet.
    case preview, breakdown, build, go, retry, retest, replan, repin, stop
    case updateTest = "update-test"
    case tierLow = "tier-low"
    case tierMedium = "tier-medium"
    case tierHigh = "tier-high"

    public var label: String { "harness:\(rawValue)" }
}
