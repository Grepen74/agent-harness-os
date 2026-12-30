import Foundation

public enum LessonKind: String, Codable, Sendable {
    case reviewFinding, brokenTest, unreliableTest, escalation, question, guardHit
}

public enum LessonConfidence: String, Codable, Sendable {
    case low, medium, high
}

public struct LessonExample: Codable, Sendable, Equatable {
    public let eventID: UUID
    public let date: Date
    public let ticket: String
}

public struct LessonGroup: Codable, Sendable, Equatable {
    public let key: String
    public let kind: LessonKind
    public let subject: String
    public let count: Int
    public let tickets: [String]
    public let examples: [LessonExample]
    public let confidence: LessonConfidence
}

public struct KnownLesson: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        case promoted, rejected
    }

    public let key: String
    public let status: Status
    public let markedAt: Date

    public init(key: String, status: Status, markedAt: Date) {
        self.key = key
        self.status = status
        self.markedAt = markedAt
    }
}

public enum LessonFinder {
    /// Finds recurring problems without changing the ledger or the known lessons.
    public static func groups(
        in events: [LedgerEvent], since: Date? = nil, known: [KnownLesson] = [], calendar: Calendar = .current
    ) -> [LessonGroup] {
        let start = since.map { calendar.startOfDay(for: $0) }
        let marked = Dictionary(known.map { ($0.key, $0.markedAt) }, uniquingKeysWith: max)
        var tickets: [NodeID: String] = [:]
        var diagnoses: Set<LandingDiagnosis> = []
        for event in events {
            switch event.kind {
            case .nodeCreated(let spec, let ticket):
                tickets[spec.id] = ticket
            case .unreliableTestDiagnosed(_, let landing):
                if let node = event.node, case .agent(let run, _) = event.by {
                    diagnoses.insert(LandingDiagnosis(run: NodeRun(node: node, run: run), landing: landing))
                }
            default: break
            }
        }

        var grouped: [Identity: [Occurrence]] = [:]
        var legacyDiagnoses: Set<NodeRun> = []
        for event in events {
            guard start.map({ event.at >= $0 }) ?? true, let node = event.node, let ticket = tickets[node] else {
                continue
            }
            if case .evidenceRecorded(let evidence) = event.kind,
               isUnreliableTestDiagnosis(evidence) {
                // A single landing uses the candidate commit; a batch uses its ID as the evidence check.
                let run = NodeRun(node: node, run: evidence.checkedBy)
                guard ![evidence.commit, evidence.check].contains(where: {
                    diagnoses.contains(LandingDiagnosis(run: run, landing: $0))
                }), legacyDiagnoses.insert(run).inserted else { continue }
            }
            let example = LessonExample(eventID: event.id, date: event.at, ticket: ticket)
            for problem in problems(in: event.kind) {
                grouped[problem.identity, default: []].append(
                    Occurrence(subject: problem.subject, text: normalize(problem.text), example: example))
            }
        }
        return grouped.compactMap { identity, occurrences in
            let key = identity.key
            let fresh = if let cutoff = marked[key] {
                occurrences.filter { $0.example.date > cutoff }
            } else {
                occurrences
            }
            let tickets = Set(fresh.map(\.example.ticket))
            guard fresh.count >= 3, tickets.count >= 2, let first = fresh.first else { return nil }

            let identical = fresh.allSatisfy { $0.text == first.text }
            let confidence: LessonConfidence = if tickets.count >= 5 && identical {
                .high
            } else if tickets.count >= 3 || identical {
                .medium
            } else {
                .low
            }
            var seen: Set<UUID> = []
            var examples: [LessonExample] = []
            for occurrence in fresh where seen.insert(occurrence.example.eventID).inserted {
                examples.append(occurrence.example)
                if examples.count == 5 { break }
            }
            return LessonGroup(key: key, kind: identity.kind, subject: first.subject, count: fresh.count,
                               tickets: tickets.sorted(), examples: examples, confidence: confidence)
        }.sorted { $0.key < $1.key }
    }

    /// Attaches the matching problem text, not other findings or questions from the same event.
    public static func evidence(for groups: [LessonGroup], in records: [RecordedEvent]) -> [LessonGroupEvidence] {
        let exampleIDs = Set(groups.flatMap { $0.examples.map(\.eventID) })
        let examples = Dictionary(records.lazy.filter { exampleIDs.contains($0.event.id) }.map { ($0.event.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        return groups.map { group in
            let evidence = group.examples.compactMap { example -> LessonGroupEvidence.Example? in
                guard let record = examples[example.eventID],
                      let problem = problems(in: record.event.kind).first(where: { $0.identity.key == group.key })
                else { return nil }
                return .init(ledgerPosition: record.position, text: problem.text)
            }
            return .init(key: group.key, kind: group.kind.rawValue, count: group.count,
                         tickets: group.tickets, examples: evidence)
        }
    }

    private struct NodeRun: Hashable {
        let node: NodeID
        let run: RunID
    }

    private struct LandingDiagnosis: Hashable {
        let run: NodeRun
        let landing: String
    }

    private struct Identity: Hashable {
        let kind: LessonKind
        let parts: [String]

        var key: String {
            let canonicalParts = parts.map(\.precomposedStringWithCanonicalMapping)
            return "\(kind.rawValue):\(Hashing.sha256(Hashing.canonicalJSON(canonicalParts)))"
        }
    }

    private struct Occurrence {
        let subject: String
        let text: String
        let example: LessonExample
    }

    private struct Problem {
        let identity: Identity
        let subject: String
        let text: String

        init(_ kind: LessonKind, parts: [String], subject: String, text: String) {
            identity = Identity(kind: kind, parts: parts)
            self.subject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
            self.text = text
        }
    }

    private static func problems(in kind: EventKind) -> [Problem] {
        switch kind {
        case .reviewRecorded(let review):
            return (review.result.findings + (review.result.testFindings ?? [])).compactMap { text in
                let normalized = normalize(text)
                guard !normalized.isEmpty else { return nil }
                return Problem(.reviewFinding, parts: [review.stage.rawValue, normalized],
                               subject: "\(review.stage.rawValue): \(text.trimmingCharacters(in: .whitespacesAndNewlines))",
                               text: text)
            }
        case .brokenTestReported(let report):
            return [Problem(.brokenTest, parts: [report.testName], subject: report.testName, text: report.reason)]
        case .unreliableTestDiagnosed(let suites, _):
            return unreliableTests(suites)
        case .evidenceRecorded(let evidence) where isUnreliableTestDiagnosis(evidence):
            return unreliableTests([], text: evidence.summary)
        case .flagSet(.escalated, let reason):
            let firstLine = String(reason.prefix { !$0.isNewline })
            let normalized = normalize(firstLine)
            guard !normalized.isEmpty else { return [] }
            return [Problem(.escalation, parts: [normalized], subject: firstLine, text: firstLine)]
        case .questionsRaised(_, let questions):
            return questions.compactMap { question in
                let normalized = normalize(question.question)
                guard !normalized.isEmpty else { return nil }
                return Problem(.question, parts: [normalized], subject: question.question, text: question.question)
            }
        case .guardHitRecorded(_, let hit):
            return [Problem(.guardHit, parts: [hit.rule, hit.target], subject: "\(hit.rule): \(hit.target)", text: hit.reason)]
        default:
            return []
        }
    }

    private static func isUnreliableTestDiagnosis(_ evidence: Evidence) -> Bool {
        if let classification = evidence.failureClassification { return classification == .unreliableTests }
        // Older successful quiet reruns recorded the diagnosis only in their check summary.
        return evidence.passed && (
            evidence.summary.hasPrefix("Unreliable test: the landing check failed, then passed")
            || (evidence.check.hasSuffix(" (landing)") && evidence.summary.hasPrefix("Initial landing failure:")))
    }

    private static func unreliableTests(_ suites: [String], text: String? = nil) -> [Problem] {
        let named = Set(suites.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        return (named.isEmpty ? ["unknown suite"] : named.sorted()).map {
            Problem(.unreliableTest, parts: [$0], subject: $0, text: text ?? $0)
        }
    }

    private static func normalize(_ text: String) -> String {
        var result = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while let last = result.last, ".?! ".contains(last) { result.removeLast() }
        return result
    }
}
