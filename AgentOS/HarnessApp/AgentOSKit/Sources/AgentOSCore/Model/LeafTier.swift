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
    public enum DesignAmbiguity: Sendable {
        case none, oneChoice, openQuestions
    }

    public let filesTouched: LeafTier
    public let newContract: LeafTier
    public let designAmbiguity: LeafTier
    let fileCount: Int?

    public init(filesTouched: LeafTier, newContract: LeafTier, designAmbiguity: LeafTier) {
        self.init(filesTouched: filesTouched, newContract: newContract, designAmbiguity: designAmbiguity, fileCount: nil)
    }

    public init(fileCount: Int, hasNewContract: Bool, designAmbiguity: DesignAmbiguity) {
        let files: LeafTier = switch fileCount {
        case 1: .low
        case 2...5: .medium
        default: .high
        }
        let design: LeafTier = switch designAmbiguity {
        case .none: .low
        case .oneChoice: .medium
        case .openQuestions: .high
        }
        self.init(filesTouched: files, newContract: hasNewContract ? .medium : .low,
                  designAmbiguity: design, fileCount: fileCount > 0 ? fileCount : nil)
    }

    private init(filesTouched: LeafTier, newContract: LeafTier, designAmbiguity: LeafTier, fileCount: Int?) {
        self.filesTouched = filesTouched
        self.newContract = newContract
        self.designAmbiguity = designAmbiguity
        self.fileCount = fileCount
    }

    var tier: LeafTier { max(filesTouched, newContract, designAmbiguity) }

    func raisingFileTier(to tier: LeafTier) -> Self {
        Self(filesTouched: max(filesTouched, tier), newContract: newContract,
             designAmbiguity: designAmbiguity, fileCount: fileCount)
    }

    static let unknown = Self(filesTouched: .high, newContract: .high, designAmbiguity: .high)

    // Agent proposals can be incomplete. Ledger records use strict Codable instead.
    static func decodeProposal(from decoder: any Decoder) -> Self {
        guard let fields = try? decoder.container(keyedBy: CodingKeys.self) else { return .unknown }
        func signal(_ key: CodingKeys) -> LeafTier {
            (try? fields.decode(LeafTier.self, forKey: key)) ?? .high
        }
        let count = try? fields.decode(Int.self, forKey: .fileCount)
        return Self(filesTouched: signal(.filesTouched), newContract: signal(.newContract),
                    designAmbiguity: signal(.designAmbiguity), fileCount: count.flatMap { $0 > 0 ? $0 : nil })
    }

    var summary: String { summary(includingFileCount: false) }

    func summary(includingFileCount: Bool) -> String {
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
        guard includingFileCount, let fileCount, filesTouched != .low else {
            return "\(files), \(contract), \(ambiguity)"
        }
        let count = "\(fileCount) \(fileCount == 1 ? "file" : "files")"
        let scope = filesTouched == .high && fileCount <= 5 ? "\(count) estimated; \(files)" : count
        return "\(scope), \(contract), \(ambiguity)"
    }
}

public enum LeafTierSource: String, Codable, Sendable {
    case estimate, floor, person
}

public struct LeafTierRecord: Sendable {
    public let tier: LeafTier
    public let signals: LeafTierSignals
    public let source: LeafTierSource
}
