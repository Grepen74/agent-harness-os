import AgentOSCore
import Foundation

public enum BenchmarkRuntime: String, Codable, Sendable {
    case copilot
    case claudeCode = "claude-code"
}

public struct BenchmarkPlan: Codable, Sendable {
    public let set: BenchmarkSet
    public let outputDirectory: URL
    public let variant: String
    public let runs: Int
    public let runtime: BenchmarkRuntime
    public let harnessBuild: HarnessBuild
    public let allowModified: Bool
}

public struct BenchmarkSet: Codable, Sendable {
    public let name: String
    public let entries: [BenchmarkEntry]

    func validate() throws {
        let ids = Set(entries.compactMap(\.id))
        for (index, entry) in entries.enumerated() {
            let label = Self.entryLabel(index: index, id: entry.id, title: entry.ticket.title)
            guard BenchmarkEntry.categories.contains(entry.category) else {
                throw BenchmarkInputError(
                    "\(label): unknown category '\(entry.category)'. Use \(BenchmarkEntry.categories.joined(separator: ", ")).")
            }
            if let missing = entry.blockedBy.first(where: { !ids.contains($0) }) {
                throw BenchmarkInputError("\(label): blockedBy refers to '\(missing)', which is not an entry id in the set.")
            }
        }
        _ = try executionOrder()
    }

    func executionOrder() throws -> [Int] {
        var ids = Set<String>()
        for id in entries.compactMap(\.id) where !ids.insert(id).inserted {
            throw BenchmarkInputError("Duplicate benchmark entry id '\(id)'.")
        }
        var remaining = Array(entries.indices)
        var finished = Set<String>()
        var ordered: [Int] = []
        while !remaining.isEmpty {
            guard let next = remaining.firstIndex(where: { finished.isSuperset(of: entries[$0].blockedBy) }) else {
                let blocked = remaining.map { Self.entryLabel(index: $0, id: entries[$0].id, title: nil) }
                throw BenchmarkInputError("Cyclic or unresolved blockedBy entries: \(blocked.joined(separator: ", ")).")
            }
            let index = remaining.remove(at: next)
            if let id = entries[index].id { finished.insert(id) }
            ordered.append(index)
        }
        return ordered
    }

    static func entryLabel(index: Int, id: String?, title: String?) -> String {
        if let id { return "Entry '\(id)'" }
        return "Entry \(index + 1)" + (title.map { " ('\($0)')" } ?? "")
    }
}

public struct BenchmarkEntry: Codable, Sendable {
    static let categories = ["small", "cross-cutting", "ui", "harness-core"]

    public let id: String?
    public let repository: String
    public let commit: String
    public let ticket: BenchmarkTicket
    public let category: String
    private let budgetSetting: SetBudget
    public var budget: Double { budgetSetting.value.amount }
    public var budgetUnit: RunCostUnit { budgetSetting.value.unit }
    public let blockedBy: [String]

    private enum CodingKeys: String, CodingKey {
        case id, repository, commit, ticket, category, blockedBy
        case budgetSetting = "budget"
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decodeIfPresent(String.self, forKey: .id)
        repository = try fields.decode(String.self, forKey: .repository)
        commit = try fields.decode(String.self, forKey: .commit)
        ticket = try fields.decode(BenchmarkTicket.self, forKey: .ticket)
        category = try fields.decode(String.self, forKey: .category)
        budgetSetting = try fields.decode(SetBudget.self, forKey: .budgetSetting)
        blockedBy = try fields.decodeIfPresent([String].self, forKey: .blockedBy) ?? []
    }

    private struct SetBudget: Codable {
        let value: RunBudget

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            do {
                value = RunBudget(amount: try container.decode(Double.self), unit: .aiCredits)
            } catch DecodingError.typeMismatch {
                value = try RunBudget(from: decoder)
            }
        }

        func encode(to encoder: any Encoder) throws {
            if value.unit == .aiCredits {
                var container = encoder.singleValueContainer()
                try container.encode(value.amount)
            } else {
                try value.encode(to: encoder)
            }
        }
    }
}

public struct BenchmarkTicket: Codable, Sendable {
    public let title: String
    public let description: String
    public let acceptanceCriteria: [String]
}

struct BenchmarkInputError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) { self.message = message }
}
