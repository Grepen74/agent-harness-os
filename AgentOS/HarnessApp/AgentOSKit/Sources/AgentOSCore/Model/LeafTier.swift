public enum LeafTier: String, Codable, Sendable, Comparable, CaseIterable {
    case low, medium, high

    public static func < (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.low, .medium), (.low, .high), (.medium, .high): true
        default: false
        }
    }
}

public struct LeafTierSignals: Codable, Sendable, Hashable {
    public let filesTouched: LeafTier
    public let newContract: LeafTier
    public let designAmbiguity: LeafTier

    public init(filesTouched: LeafTier, newContract: LeafTier, designAmbiguity: LeafTier) {
        self.filesTouched = filesTouched
        self.newContract = newContract
        self.designAmbiguity = designAmbiguity
    }

    var tier: LeafTier { max(filesTouched, newContract, designAmbiguity) }

    static let unknown = Self(filesTouched: .high, newContract: .high, designAmbiguity: .high)

    // Agent proposals can be incomplete. Ledger records use strict Codable instead.
    static func decodeProposal(from decoder: any Decoder) -> Self {
        guard let fields = try? decoder.container(keyedBy: CodingKeys.self) else { return .unknown }
        func signal(_ key: CodingKeys) -> LeafTier {
            (try? fields.decode(LeafTier.self, forKey: key)) ?? .high
        }
        return Self(filesTouched: signal(.filesTouched), newContract: signal(.newContract),
                    designAmbiguity: signal(.designAmbiguity))
    }

    var summary: String {
        let files = switch filesTouched {
        case .low: "1 file"
        case .medium: "2–5 files or a path pattern"
        case .high: "high or unknown file scope"
        }
        let contract = switch newContract {
        case .low: "no new contract"
        case .medium: "new dependency, contract or public API"
        case .high: "high or unknown contract risk"
        }
        let ambiguity = switch designAmbiguity {
        case .low: "no open questions"
        case .medium: "one design choice"
        case .high: "open questions or unknown design risk"
        }
        return "\(files), \(contract), \(ambiguity)"
    }
}

public enum LeafTierSource: String, Codable, Sendable {
    case estimate, floor
}

public struct LeafTierRecord: Sendable {
    public let tier: LeafTier
    public let signals: LeafTierSignals
    public let source: LeafTierSource
}
