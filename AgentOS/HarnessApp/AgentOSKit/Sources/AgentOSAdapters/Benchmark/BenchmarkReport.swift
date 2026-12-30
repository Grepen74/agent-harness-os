import AgentOSCore
import Foundation

public struct BenchmarkReport: Codable, Sendable {
    public enum Category: String, Codable, CaseIterable, Sendable {
        case small
        case crossCutting = "cross-cutting"
        case ui
        case harnessCore = "harness-core"
    }

    public enum BaselineResult: Sendable {
        case passed
        case failed
        case setupFailed(reason: String)
    }

    public struct SetEntry: Codable, Sendable {
        public let position: Int
        public let id: String?
        public let repository: String
        public let commit: String
        public let ticket: BenchmarkTicket
    }

    public struct SetIdentity: Codable, Sendable {
        public struct Entry: Codable, Sendable {
            public let id: String?
            public let commit: String
            public let ticket: BenchmarkTicket
        }

        public let name: String
        public let entries: [Entry]

        init(set: BenchmarkSet) {
            name = set.name
            entries = set.entries.map { Entry(id: $0.id, commit: $0.commit, ticket: $0.ticket) }
        }
    }

    public struct Entry: Sendable {
        public let id: String
        public let title: String
        public let category: Category
        public let budget: Double
        public let budgetUnit: RunCostUnit
        public let setEntry: SetEntry?

        public init(id: String, title: String, category: Category, budget: Double, budgetUnit: RunCostUnit = .aiCredits,
                    setEntry: SetEntry? = nil) {
            self.id = id
            self.title = title
            self.category = category
            self.budget = budget
            self.budgetUnit = budgetUnit
            self.setEntry = setEntry
        }
    }

    public struct EntryRun: Sendable {
        public let entry: Entry
        public let runNumber: Int
        public let baseline: BaselineResult
        public let ledger: [RecordedEvent]
        public let wallTime: TimeInterval
        public let repository: URL?
        public let storage: URL?
        public let reason: String?
        public let runtime: String?

        public init(entry: Entry, runNumber: Int, baseline: BaselineResult, ledger: [RecordedEvent],
                    wallTime: TimeInterval, repository: URL? = nil, storage: URL? = nil, reason: String? = nil,
                    runtime: String? = nil) {
            self.entry = entry
            self.runNumber = runNumber
            self.baseline = baseline
            self.ledger = ledger
            self.wallTime = wallTime
            self.repository = repository
            self.storage = storage
            self.reason = reason
            self.runtime = runtime
        }
    }

    public struct EntryResult: Codable, Sendable {
        public let entryID: String
        public let title: String
        public let category: Category
        public let runNumber: Int
        public let baselineResult: String
        public let budget: Double
        public let budgetUnit: RunCostUnit
        public let costs: [RunCostUnit: Double]
        public let runsNotCoveredByBudget: [RunID]
        public let overBudget: Bool
        public let wallTime: TimeInterval
        public let leaves: [Leaf]
        public let repository: URL?
        public let storage: URL?
        public let baselinePassed: Bool?
        public let reason: String?
        public let setEntry: SetEntry?
        public let runtime: String?
        public var aiCredits: Double { costs[.aiCredits, default: 0] }
        public var runIndex: Int { runNumber }
    }

    public struct Leaf: Codable, Sendable {
        public let nodeID: NodeID
        public let ticket: String
        public let title: String
        public let proven: Bool
        public let completedUnattended: Bool
        public let stopReason: String
        public let integration: Bool
        public let costs: [RunCostUnit: Double]
        public let agentRuns: Int
        public let landingAttempts: Int
        public let configurationFingerprints: [String]
        public var aiCredits: Double { costs[.aiCredits, default: 0] }
        public var reason: String? {
            if completedUnattended { return nil }
            if stopReason.hasPrefix("Needs input:") { return "Needs input" }
            return stopReason
        }
    }

    public struct CategoryTotals: Codable, Sendable {
        public let category: Category
        public let totals: Totals
    }

    public struct Totals: Codable, Sendable {
        public let leavesStarted: Int
        public let leavesCompletedUnattended: Int
        public let shareCompletedUnattended: Double?
        public let costs: [RunCostUnit: Double]
        public let agentRuns: Int
        public var aiCredits: Double { costs[.aiCredits, default: 0] }
        public var completedUnattended: Int { leavesCompletedUnattended }
        public var completedUnattendedShare: Double { shareCompletedUnattended ?? 0 }
    }

    public let harnessBuild: HarnessBuild
    public let allowModified: Bool
    public let setName: String?
    public let setIdentity: SetIdentity?
    public let configurationParts: [String: RunConfigurationParts]?
    public let entryRuns: [EntryResult]
    public var entries: [EntryResult] { entryRuns }
    public let categories: [CategoryTotals]
    public let overall: Totals
}

public typealias BenchmarkEntryRunReport = BenchmarkReport.EntryResult

extension BenchmarkReport.EntryResult {
    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        entryID = try fields.decode(String.self, forKey: .entryID)
        title = try fields.decode(String.self, forKey: .title)
        category = try fields.decode(BenchmarkReport.Category.self, forKey: .category)
        runNumber = try fields.decode(Int.self, forKey: .runNumber)
        baselineResult = try fields.decode(String.self, forKey: .baselineResult)
        budget = try fields.decode(Double.self, forKey: .budget)
        budgetUnit = try fields.decodeIfPresent(RunCostUnit.self, forKey: .budgetUnit) ?? .aiCredits
        costs = try fields.reportCosts(forKey: .costs, from: decoder)
        runsNotCoveredByBudget = try fields.decodeIfPresent([RunID].self, forKey: .runsNotCoveredByBudget) ?? []
        overBudget = try fields.decode(Bool.self, forKey: .overBudget)
        wallTime = try fields.decode(TimeInterval.self, forKey: .wallTime)
        leaves = try fields.decode([BenchmarkReport.Leaf].self, forKey: .leaves)
        repository = try fields.decodeIfPresent(URL.self, forKey: .repository)
        storage = try fields.decodeIfPresent(URL.self, forKey: .storage)
        baselinePassed = try fields.decodeIfPresent(Bool.self, forKey: .baselinePassed)
        reason = try fields.decodeIfPresent(String.self, forKey: .reason)
        setEntry = try fields.decodeIfPresent(BenchmarkReport.SetEntry.self, forKey: .setEntry)
        runtime = try fields.decodeIfPresent(String.self, forKey: .runtime)
    }
}

extension BenchmarkReport.Leaf {
    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        nodeID = try fields.decode(NodeID.self, forKey: .nodeID)
        ticket = try fields.decode(String.self, forKey: .ticket)
        title = try fields.decode(String.self, forKey: .title)
        proven = try fields.decode(Bool.self, forKey: .proven)
        completedUnattended = try fields.decode(Bool.self, forKey: .completedUnattended)
        stopReason = try fields.decode(String.self, forKey: .stopReason)
        integration = try fields.decode(Bool.self, forKey: .integration)
        costs = try fields.reportCosts(forKey: .costs, from: decoder)
        agentRuns = try fields.decode(Int.self, forKey: .agentRuns)
        landingAttempts = try fields.decode(Int.self, forKey: .landingAttempts)
        configurationFingerprints = try fields.decode([String].self, forKey: .configurationFingerprints)
    }
}

extension BenchmarkReport.Totals {
    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        leavesStarted = try fields.decode(Int.self, forKey: .leavesStarted)
        leavesCompletedUnattended = try fields.decode(Int.self, forKey: .leavesCompletedUnattended)
        shareCompletedUnattended = try fields.decodeIfPresent(Double.self, forKey: .shareCompletedUnattended)
        costs = try fields.reportCosts(forKey: .costs, from: decoder)
        agentRuns = try fields.decode(Int.self, forKey: .agentRuns)
    }
}

private enum LegacyReportCostKey: String, CodingKey {
    case aiCredits
}

private extension KeyedDecodingContainer {
    func reportCosts(forKey key: Key, from decoder: any Decoder) throws -> [RunCostUnit: Double] {
        if contains(key) { return try decode([RunCostUnit: Double].self, forKey: key) }
        let legacy = try decoder.container(keyedBy: LegacyReportCostKey.self)
        return [.aiCredits: try legacy.decode(Double.self, forKey: .aiCredits)]
    }
}
