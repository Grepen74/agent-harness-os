public struct LessonGroupEvidence: Encodable, Sendable {
    public struct Example: Encodable, Sendable {
        public let ledgerPosition: Int
        public let text: String

        public init(ledgerPosition: Int, text: String) {
            self.ledgerPosition = ledgerPosition
            self.text = text
        }
    }

    public let key: String
    public let kind: String
    public let count: Int
    public let tickets: [String]
    public let examples: [Example]

    public init(key: String, kind: String, count: Int, tickets: [String], examples: [Example]) {
        self.key = key
        self.kind = kind
        self.count = count
        self.tickets = tickets
        self.examples = examples
    }
}

public enum LessonPlacement: String, Decodable, Sendable, Equatable {
    case agentsMD, rolePrompt, readinessScanCheck, preflightCheck
}

public struct LessonSuggestion: Decodable, Sendable {
    public let rule: String
    public let placement: LessonPlacement
}
