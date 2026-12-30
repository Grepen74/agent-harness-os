import Foundation

/// The actor is supplied by the client adapter after it verifies the person's identity.
public struct HarnessRequest: Sendable {
    public static let currentVersion = 1

    public enum Command: Codable, Sendable, Equatable {
        case setRunning(Bool)
        case stopRun(node: NodeID, run: RunID)
        case stopPreview(run: RunID)
        case rescan
        case baseline
        case verifyChain
        case named(String, arguments: Data)

        var auditSummary: String {
            switch self {
            case .setRunning(let running): running ? "Run" : "Pause"
            case .stopRun(let node, let run): "stop run \(run) on \(node)"
            case .stopPreview(let run): "stop preview \(run)"
            case .rescan: "rescan"
            case .baseline: "baseline"
            case .verifyChain: "verify chain"
            case .named(let name, _): name
            }
        }
    }

    public let version: Int
    public let id: UUID
    public let command: Command
    public let actor: Participant

    public init(version: Int, id: UUID, command: Command, actor: Participant) {
        self.version = version
        self.id = id
        self.command = command
        self.actor = actor
    }
}

public struct HarnessReply: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case result(Data)
        case rejected(String)
    }

    public let id: UUID
    public let outcome: Outcome
}

/// One per running harness. Keeps read-only replies and rejections until the harness restarts.
public actor HarnessRequestHandler {
    private typealias Answer = (actor: Participant, outcome: HarnessReply.Outcome)

    private let ledger: Ledger
    private let perform: @Sendable (HarnessRequest.Command, String) async -> HarnessReply.Outcome
    private var readOnly: [String: @Sendable (Data, String) async -> HarnessReply.Outcome] = [:]
    private var replies: [UUID: Task<Answer, Never>] = [:]

    public init(ledger: Ledger,
                perform: @escaping @Sendable (HarnessRequest.Command, String) async -> HarnessReply.Outcome) {
        self.ledger = ledger
        self.perform = perform
    }

    public func registerReadOnly(_ name: String,
                                 perform: @escaping @Sendable (Data, String) async -> HarnessReply.Outcome) {
        readOnly[name] = perform
    }

    public func handle(_ request: HarnessRequest) async -> HarnessReply {
        guard request.version == HarnessRequest.currentVersion else {
            return HarnessReply(id: request.id, outcome: .rejected("Unsupported request version \(request.version)."))
        }
        guard case .human(let person) = request.actor else {
            return HarnessReply(id: request.id, outcome: .rejected("The request actor must be a verified human."))
        }
        guard !person.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return HarnessReply(id: request.id, outcome: .rejected("The human actor must have a non-empty name."))
        }

        let task: Task<Answer, Never>
        if let existing = replies[request.id] {
            task = existing
        } else {
            // Publish the task before awaiting anything so simultaneous retries share the execution.
            task = Task { await answer(request, person: person) }
            replies[request.id] = task
        }
        let answer = await task.value
        let outcome = answer.actor == request.actor
            ? answer.outcome : .rejected("This request ID belongs to a different actor.")
        return HarnessReply(id: request.id, outcome: outcome)
    }

    private func answer(_ request: HarnessRequest, person: String) async -> Answer {
        if let record = await ledger.requestRecord(id: request.id),
           case .requestRecorded(_, _, let result) = record.event.kind {
            return (record.event.by, .result(result))
        }
        return (request.actor, await execute(request, person: person))
    }

    private func execute(_ request: HarnessRequest, person: String) async -> HarnessReply.Outcome {
        switch request.command {
        case .named(let name, let arguments):
            guard let operation = readOnly[name] else { return .rejected("Unknown request command '\(name)'.") }
            return await operation(arguments, person)
        case .verifyChain:
            // Verification must work without writing, even when the ledger is broken.
            return await perform(request.command, person)
        case .setRunning, .stopRun, .stopPreview, .rescan, .baseline:
            do {
                try await ledger.checkWritable()
            } catch {
                return .rejected("The command was not run: \(error).")
            }
            let outcome = await perform(request.command, person)
            guard case .result(let result) = outcome else { return outcome }
            do {
                try await ledger.append([LedgerEvent(node: nil, by: request.actor,
                    kind: .requestRecorded(id: request.id, command: request.command, result: result))])
                try await ledger.synchronize()
            } catch {
                return .rejected("The command ran, but its request record could not be saved: \(error). "
                                 + "Check the ledger before submitting a new request.")
            }
            return outcome
        }
    }
}
