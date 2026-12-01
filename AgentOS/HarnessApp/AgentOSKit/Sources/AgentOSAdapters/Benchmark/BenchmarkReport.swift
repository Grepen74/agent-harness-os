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

    public struct Entry: Sendable {
        public let id: String
        public let title: String
        public let category: Category
        public let budget: Double

        public init(id: String, title: String, category: Category, budget: Double) {
            self.id = id
            self.title = title
            self.category = category
            self.budget = budget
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

        public init(entry: Entry, runNumber: Int, baseline: BaselineResult, ledger: [RecordedEvent],
                    wallTime: TimeInterval, repository: URL? = nil, storage: URL? = nil, reason: String? = nil) {
            self.entry = entry
            self.runNumber = runNumber
            self.baseline = baseline
            self.ledger = ledger
            self.wallTime = wallTime
            self.repository = repository
            self.storage = storage
            self.reason = reason
        }
    }

    public struct EntryResult: Codable, Sendable {
        public let entryID: String
        public let title: String
        public let category: Category
        public let runNumber: Int
        public let baselineResult: String
        public let budget: Double
        public let aiCredits: Double
        public let overBudget: Bool
        public let wallTime: TimeInterval
        public let leaves: [Leaf]
        public let repository: URL?
        public let storage: URL?
        public let baselinePassed: Bool?
        public let reason: String?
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
        public let aiCredits: Double
        public let agentRuns: Int
        public let landingAttempts: Int
        public let configurationFingerprints: [String]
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
        public let aiCredits: Double
        public let agentRuns: Int
        public var completedUnattended: Int { leavesCompletedUnattended }
        public var completedUnattendedShare: Double { shareCompletedUnattended ?? 0 }
    }

    public let harnessBuild: HarnessBuild
    public let allowModified: Bool
    public let entryRuns: [EntryResult]
    public var entries: [EntryResult] { entryRuns }
    public let categories: [CategoryTotals]
    public let overall: Totals
}

public typealias BenchmarkEntryRunReport = BenchmarkReport.EntryResult
