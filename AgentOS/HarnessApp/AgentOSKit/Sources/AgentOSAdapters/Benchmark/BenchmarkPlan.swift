import AgentOSCore
import Foundation

public struct BenchmarkPlan: Codable, Sendable {
    public let set: BenchmarkSet
    public let outputDirectory: URL
    public let variant: String
    public let runs: Int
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
    public let budget: Double
    public let blockedBy: [String]

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decodeIfPresent(String.self, forKey: .id)
        repository = try fields.decode(String.self, forKey: .repository)
        commit = try fields.decode(String.self, forKey: .commit)
        ticket = try fields.decode(BenchmarkTicket.self, forKey: .ticket)
        category = try fields.decode(String.self, forKey: .category)
        budget = try fields.decode(Double.self, forKey: .budget)
        blockedBy = try fields.decodeIfPresent([String].self, forKey: .blockedBy) ?? []
    }
}

public struct BenchmarkTicket: Codable, Sendable {
    public let title: String
    public let description: String
    public let acceptanceCriteria: [String]
}

struct BenchmarkInputError: Error {
    let message: String

    init(_ message: String) { self.message = message }
}
