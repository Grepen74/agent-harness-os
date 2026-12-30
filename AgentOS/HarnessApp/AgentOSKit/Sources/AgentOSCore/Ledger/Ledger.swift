import Foundation

private extension EventKind {
    var answeredRequestID: UUID? {
        switch self {
        case .requestRecorded(let id, _, _), .settingsChanged(let id, _): id
        default: nil
        }
    }
}

public enum LedgerError: Error, CustomStringConvertible {
    case conflict(node: NodeID, expected: Int, current: Int)
    case notAllowed(String)
    case unreadable(String)

    public var description: String {
        switch self {
        case .conflict(let node, let expected, let current):
            "Conflict on \(node): expected version \(expected), ledger has \(current)"
        case .notAllowed(let reason): "Not allowed: \(reason)"
        case .unreadable(let reason): "Ledger unreadable: \(reason)"
        }
    }
}

public struct ChainReport: Codable, Sendable {
    public struct Problem: Codable, Sendable {
        public let position: Int
        public let reason: String

        public init(position: Int, reason: String) {
            self.position = position
            self.reason = reason
        }
    }

    public let checked: Int
    public let problem: Problem?
    public var isIntact: Bool { problem == nil }

    public init(checked: Int, problem: Problem?) {
        self.checked = checked
        self.problem = problem
    }
}

/// The harness's memory for ONE system: an append-only, hash-chained event log.
///
/// The ledger decides what may be written; a `LedgerStore` keeps the records (a JSON-lines file to
/// start with). Production (doc 04 §7): a database with append-only permissions, the hash anchored
/// somewhere the operators can't change, big files in artifact storage, point-in-time-recovery backups.
public actor Ledger: HarnessLedgerRefreshSource {
    public nonisolated let ledgerID = UUID()
    private let store: any LedgerStore
    private var records: [RecordedEvent] = []
    private var recordsByNode: [NodeID: [RecordedEvent]] = [:]
    private var requestRecords: [UUID: RecordedEvent] = [:]
    private var knownIDs: Set<UUID> = []
    private var ignoredCommentIDs: [String: Set<UUID>] = [:]
    private var state = WorkingState()
    private var subscribers: [UUID: AsyncStream<RecordedEvent>.Continuation] = [:]
    private var verification = LedgerVerification()
    var interruptedRepositoryBaselines: [String] = []

    public init(store: any LedgerStore = InMemoryLedgerStore()) throws {
        self.store = store
        let stored = try store.readForVerification(after: nil)
        for record in stored.records {
            records.append(record)
            if let node = record.event.node { recordsByNode[node, default: []].append(record) }
            if let id = record.event.kind.answeredRequestID, requestRecords[id] == nil {
                requestRecords[id] = record
            }
            knownIDs.insert(record.event.id)
            if case .commentIgnored(let ticket, let commentID, _) = record.event.kind {
                ignoredCommentIDs[ticket, default: []].insert(commentID)
            }
            state.apply(record)
        }
        _ = verification.check(stored, expectedCount: records.count)
        interruptedRepositoryBaselines = state.jobHistory.byID.values.compactMap { execution in
            guard execution.job.node == nil, execution.job.kind == .check(.baseline),
                  case .open = execution.status else { return nil }
            return execution.job.id
        }.sorted()
    }

    // MARK: Reading

    public func workingState() -> WorkingState { state }

    public func allRecords() -> [RecordedEvent] { records }

    func requestRecord(id: UUID) -> RecordedEvent? {
        guard let record = requestRecords[id] else { return nil }
        if let failure = verification.failure, record.position >= failure.checked { return nil }
        return record
    }

    /// Complete history for one node, in ledger order (not timestamp order).
    public func records(for node: NodeID) -> [RecordedEvent] { recordsByNode[node] ?? [] }

    /// Captures complete legacy and indexed history at the same ledger position.
    public func historySnapshot() -> LedgerHistorySnapshot {
        LedgerHistorySnapshot(records: records, recordsByNode: recordsByNode)
    }

    /// Bounded, exclusive-position transfer in append order.
    public func records(after position: Int, limit: Int) -> [RecordedEvent] {
        guard limit > 0, position < records.count - 1 else { return [] }
        let start = position < 0 ? 0 : position + 1
        let count = min(limit, records.count - start)
        return Array(records[start..<(start + count)])
    }

    /// Filters the complete ledger before collecting only the newest requested rows.
    public func pageSnapshot(node: NodeID?, kind: LedgerEventKind?, limit: Int) -> LedgerPageSnapshot {
        let candidates = node.map { recordsByNode[$0] ?? [] } ?? records
        let limit = max(0, limit)
        guard let kind else {
            return LedgerPageSnapshot(
                ledgerID: ledgerID, totalCount: records.count, matchingCount: candidates.count,
                nodeIDs: recordsByNode.keys.sorted(), records: Array(candidates.suffix(limit).reversed()))
        }
        var matchingCount = 0
        var page: [RecordedEvent] = []
        for record in candidates.reversed() {
            guard LedgerEventKind(record.event.kind) == kind else { continue }
            matchingCount += 1
            if page.count < limit { page.append(record) }
        }
        return LedgerPageSnapshot(ledgerID: ledgerID, totalCount: records.count,
                                  matchingCount: matchingCount, nodeIDs: recordsByNode.keys.sorted(),
                                  records: page)
    }

    /// The live event stream (doc 06): views subscribe and redraw on every new event.
    public func subscribe() -> AsyncStream<RecordedEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<RecordedEvent>.makeStream()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    // MARK: Writing (append only: there is deliberately no update or delete)

    /// Writes all events or none.
    /// - `expecting`: node → version the caller based its decision on. If the node changed since,
    ///   the write is refused (compare-and-swap) and the caller simply looks again next round.
    /// - Events whose id is already in the ledger are skipped (idempotent retries).
    @discardableResult
    public func append(_ events: [LedgerEvent], expecting: [NodeID: Int] = [:]) throws -> [RecordedEvent] {
        try append(events, expecting: expecting, runBudget: nil)
    }

    struct RunBudgetReached: Error, CustomStringConvertible {
        let description: String
    }

    func checkRunBudget(_ budget: RunBudget) throws {
        guard budget.isReached(in: state) else { return }
        let used = state.totalRecordedCosts[budget.unit, default: 0]
        let limit = switch budget.unit {
        case .aiCredits: "AI-credit budget reached (\(used) of \(budget.amount) AI credits)"
        case .usd: "USD budget reached (\(used) of \(budget.summary))"
        }
        throw RunBudgetReached(description: "\(limit); no new agent runs will start.")
    }

    @discardableResult
    func append(_ events: [LedgerEvent], expecting: [NodeID: Int], runBudget: RunBudget?) throws -> [RecordedEvent] {
        try append(events, expecting: expecting, runBudget: runBudget, jobIntake: false)
    }

    @discardableResult
    func appendJobEvent(node: NodeID?, kind: EventKind) throws -> UUID {
        let event = LedgerEvent(node: node, by: .reconciler, kind: kind)
        try append([event], expecting: [:], runBudget: nil, jobIntake: true)
        return event.id
    }

    func appendIssuingJob(_ events: [LedgerEvent], job: Job, claim: JobClaim,
                          expecting: [NodeID: Int], runBudget: RunBudget?) throws {
        try Task.checkCancellation()
        guard claim.jobID == job.id else {
            throw LedgerError.notAllowed("Claim job ID \(claim.jobID) does not match job \(job.id).")
        }
        guard state.jobHistory.byID[job.id] == nil else {
            throw LedgerError.notAllowed("Job \(job.id) already has an issued claim.")
        }
        let issued = LedgerEvent(node: job.node, by: .reconciler, kind: .jobIssued(job: job, claim: claim),
                                 at: events.first?.at ?? Date())
        // A nested job must be visible when its run start is projected so it doesn't replace the parent.
        let batch = job.parentRun == nil ? events + [issued] : [issued] + events
        try append(batch, expecting: expecting, runBudget: runBudget, jobIntake: true)
    }

    @discardableResult
    private func append(_ events: [LedgerEvent], expecting: [NodeID: Int], runBudget: RunBudget?,
                        jobIntake: Bool) throws -> [RecordedEvent] {
        var seen: Set<UUID> = []
        var ignored = ignoredCommentIDs
        var fresh = events.filter { event in
            guard !knownIDs.contains(event.id), seen.insert(event.id).inserted else { return false }
            if case .commentIgnored(let ticket, let commentID, _) = event.kind {
                return ignored[ticket, default: []].insert(commentID).inserted
            }
            return true
        }
        guard !fresh.isEmpty else { return [] }
        try checkWritable(appending: fresh)
        if let runBudget { try checkRunBudget(runBudget) }

        for (node, expected) in expecting {
            let current = state.nodes[node]?.version ?? -1
            guard current == expected else { throw LedgerError.conflict(node: node, expected: expected, current: current) }
        }
        for event in fresh { try validate(event, jobIntake: jobIntake) }

        fresh += claimClosures(forFinishesIn: fresh)

        var new: [RecordedEvent] = []
        var previousHash = records.last?.hash ?? RecordedEvent.genesisHash
        for (offset, event) in fresh.enumerated() {
            let record = RecordedEvent(position: records.count + offset, event: event, previousHash: previousHash)
            new.append(record)
            previousHash = record.hash
        }

        try store.append(new)
        ignoredCommentIDs = ignored
        for record in new {
            records.append(record)
            if let node = record.event.node { recordsByNode[node, default: []].append(record) }
            if let id = record.event.kind.answeredRequestID, requestRecords[id] == nil {
                requestRecords[id] = record
            }
            knownIDs.insert(record.event.id)
            state.apply(record)
            for continuation in subscribers.values { continuation.yield(record) }
        }
        return new
    }

    func checkWritable(appending events: [LedgerEvent] = []) throws {
        // Writing on top of a broken chain would only bury the problem (and fork it further).
        if let problem = verification.failure?.problem {
            throw LedgerError.notAllowed("the ledger's chain is broken at #\(problem.position) (\(problem.reason)); "
                                         + "nothing more is written until a person repairs it")
        }
        // A sealed ledger lives on another Mac now; only bringing it in, on that Mac, writes again.
        if let move = state.movedAway, events.isEmpty || !events.allSatisfy({
            if case .harnessMoveImported(move, _, _) = $0.kind { true } else { false }
        }) {
            throw LedgerError.notAllowed("this ledger was moved to another Mac (move \(move)); nothing more is "
                                         + "written here")
        }
    }

    /// Rules the ledger enforces itself, so a bug elsewhere can't break them.
    private func validate(_ event: LedgerEvent, jobIntake: Bool) throws {
        switch event.kind {
        case .jobIssued, .jobClaimClosed, .jobResultAccepted:
            guard jobIntake else { throw LedgerError.notAllowed("job events must use the ledger's job intake") }
        case .gateOpened:
            guard event.by.canApproveDesignedGates else {
                throw LedgerError.notAllowed("only humans or benchmarks acting on their behalf can open gates")
            }
        case .testUpdatesApproved:
            guard event.by.isHuman else { throw LedgerError.notAllowed("only humans can approve test updates") }
        case .requirementVerificationRetryRequested:
            guard event.by.isHuman else { throw LedgerError.notAllowed("only humans can retry final verification") }
        case .requirementPublicationRetryRequested:
            guard event.by.isHuman else { throw LedgerError.notAllowed("only humans can retry publication") }
        case .ledgerCutBack:
            guard event.by.isHuman else { throw LedgerError.notAllowed("only humans can cut the ledger back") }
        case .requestRecorded, .settingsChanged:
            guard case .human(let name) = event.by, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw LedgerError.notAllowed("request records must name the human who asked for the command")
            }
            if case .requestRecorded(_, .changeSettings, _) = event.kind {
                throw LedgerError.notAllowed("settings requests must be recorded as a settings-change audit")
            }
        case .harnessMoveSealed:
            guard event.by.isHuman else { throw LedgerError.notAllowed("only humans can move the harness") }
        case .harnessMoveImported(let move, _, _):
            guard event.by.isHuman else { throw LedgerError.notAllowed("only humans can move the harness") }
            guard state.movedAway == move else {
                throw LedgerError.notAllowed("the ledger wasn't sealed for move \(move)")
            }
        case .evidenceRecorded(let evidence), .landingReworkNeeded(let evidence),
             .requirementVerificationFinished(let evidence):
            guard case .agent(let run, .verifier) = event.by, run == evidence.checkedBy else {
                throw LedgerError.notAllowed("evidence must be recorded by the verifier run that produced it")
            }
            guard evidence.builtBy != evidence.checkedBy else {
                throw LedgerError.notAllowed("builder ≠ checker: a run can't verify its own work")
            }
        case .nodeCreated(let spec, _):
            guard state.nodes[spec.id] == nil else { throw LedgerError.notAllowed("node \(spec.id) already exists") }
        default:
            break
        }
    }

    /// Records a readiness scan, unless it's the same as the latest one: rescanning an unchanged repo
    /// doesn't grow the ledger. Returns whether it was recorded.
    @discardableResult
    public func record(_ scan: ReadinessScan, by participant: Participant = .adapter("Readiness scan")) throws -> Bool {
        guard state.readiness != scan else { return false }
        try append([LedgerEvent(node: nil, by: participant, kind: .readinessScanned(scan))])
        return true
    }

    /// Records a baseline run on the default branch.
    public func record(_ baseline: Baseline, by participant: Participant = .adapter("Baseline check")) throws {
        try append([LedgerEvent(node: nil, by: participant, kind: .baselineChecked(baseline))])
    }

    public func recordHarnessPause(reason: String) throws {
        guard state.isRunning else { return }
        try append([LedgerEvent(node: nil, by: .reconciler, kind: .harnessPaused(reason: reason))])
    }

    /// Runs `body` while nothing else can append, for maintenance outside the normal flow (e.g. restoring
    /// storage from a backup). Reload the ledger afterwards if storage changed.
    public func exclusively<T: Sendable>(_ body: @Sendable () throws -> T) throws -> T { try body() }

    /// Makes what was appended durable on disk, before anything else depends on it (sealing for a move).
    public func synchronize() throws { try store.synchronize() }

    // MARK: Auditing

    /// Re-reads every stored record and checks that each matches its hash and links to the one before.
    /// Production: also compare the last hash with an anchor stored outside the ledger (doc: `isIntact` discussion).
    public func verifyChain() -> ChainReport {
        do {
            return verification.check(try store.readForVerification(after: nil), expectedCount: records.count)
        } catch {
            return verification.fail(reason: "\(error)")
        }
    }

    public func verifyIncrementally() -> ChainReport {
        if let failure = verification.failure { return failure }
        do {
            return verification.check(
                try store.readForVerification(after: verification.checkpoint), expectedCount: records.count)
        } catch {
            return verification.fail(reason: "\(error)")
        }
    }

    /// The last failed chain check (at load, by a round, or by Verify chain), until a full check passes.
    public func chainProblem() -> ChainReport? { verification.failure }

    /// How many records, from the first, match their hashes and each follow the one before.
    public nonisolated static func intactPrefixCount(of records: [RecordedEvent]) -> Int {
        var previous: RecordedEvent?
        for (index, record) in records.enumerated() {
            guard record.isIntact, record.follows(previous) else { return index }
            previous = record
        }
        return records.count
    }

    public func verificationStatistics() -> LedgerVerificationStatistics {
        LedgerVerificationStatistics(
            decodedRecords: verification.decodedRecords, hashedRecords: verification.hashedRecords)
    }
}
