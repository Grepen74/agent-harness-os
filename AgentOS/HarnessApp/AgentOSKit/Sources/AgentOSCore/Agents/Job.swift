import Foundation

public enum JobCheckKind: String, Codable, Sendable, Equatable {
    case leafCheck, baseline, landingCheck, finalVerification

    var title: String {
        switch self {
        case .leafCheck: "leaf check"
        case .baseline: "baseline"
        case .landingCheck: "landing check"
        case .finalVerification: "final verification"
        }
    }
}

public enum JobKind: Codable, Sendable, Equatable {
    case agent(AgentRole)
    case lessonWriter
    case check(JobCheckKind)

    var title: String {
        switch self {
        case .agent(let role): role.title
        case .lessonWriter: "lesson writer"
        case .check(let check): check.title
        }
    }
}

public struct Job: Codable, Sendable, Equatable {
    public let contractVersion: Int
    public let id: String
    public let node: NodeID?
    public let run: RunID
    public let kind: JobKind
    public let startingCommit: String?
    public let requirements: [String: String]
    public let policyFingerprint: String
    public let parentRun: RunID?
    public let checkSuite: String?

    public init(contractVersion: Int = JobResult.currentContractVersion, id: String, node: NodeID?, run: RunID,
                kind: JobKind, startingCommit: String?, requirements: [String: String] = [:],
                policyFingerprint: String = "", parentRun: RunID? = nil, checkSuite: String? = nil) {
        self.contractVersion = contractVersion
        self.id = id
        self.node = node
        self.run = run
        self.kind = kind
        self.startingCommit = startingCommit
        self.requirements = requirements
        self.policyFingerprint = policyFingerprint
        self.parentRun = parentRun
        self.checkSuite = checkSuite
    }

    var ledgerSummary: String {
        "job \(id) · run \(run) · \(kind.title)" + (startingCommit.map { " · start \($0.prefix(8))" } ?? "")
    }
}

public struct JobClaim: Codable, Sendable, Equatable {
    public let contractVersion: Int
    public let id: String
    public let jobID: String
    public let runnerID: String

    public init(contractVersion: Int = JobResult.currentContractVersion, id: String, jobID: String, runnerID: String) {
        self.contractVersion = contractVersion
        self.id = id
        self.jobID = jobID
        self.runnerID = runnerID
    }
}

public struct JobResult: Codable, Sendable, Equatable {
    public static let currentContractVersion = 1

    public let contractVersion: Int
    public let jobID: String
    public let claimID: String
    public let runnerID: String
    public let outcome: String
    public let model: String?
    public let output: String
    public let commitReferences: [String]
    public let evidenceFiles: [StoredArtifact]
    public let toolVersions: [String: String]
    public let runtimeVersions: [String: String]
    public let checkOutput: CheckOutput?

    public init(contractVersion: Int, jobID: String, claimID: String, runnerID: String, outcome: String,
                output: String, commitReferences: [String], evidenceFiles: [StoredArtifact],
                toolVersions: [String: String], runtimeVersions: [String: String], model: String? = nil,
                checkOutput: CheckOutput? = nil) {
        self.contractVersion = contractVersion
        self.jobID = jobID
        self.claimID = claimID
        self.runnerID = runnerID
        self.outcome = outcome
        self.model = model
        self.output = output
        self.commitReferences = commitReferences
        self.evidenceFiles = evidenceFiles
        self.toolVersions = toolVersions
        self.runtimeVersions = runtimeVersions
        self.checkOutput = checkOutput
    }

    var ledgerVersionSummary: String {
        let groups = [("Tools", toolVersions), ("Runtimes", runtimeVersions)].compactMap { label, versions in
            versions.isEmpty ? nil : "\(label): " + versions.sorted { $0.key < $1.key }
                .map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        }
        return groups.isEmpty ? "" : "\n" + groups.joined(separator: " · ")
    }
}

public struct JobExecution: Sendable {
    public let job: Job
    public let claim: JobClaim
    public var result: JobResult? {
        if case .accepted(let result, _) = status { return result }
        return nil
    }

    enum Status: Sendable {
        case open
        case closed
        case accepted(JobResult, acknowledgement: UUID)
    }

    var status: Status = .open
}
