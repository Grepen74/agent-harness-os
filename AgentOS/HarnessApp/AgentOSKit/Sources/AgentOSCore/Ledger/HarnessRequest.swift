import Foundation

/// The actor is supplied by the client adapter after it verifies the person's identity.
public struct HarnessRequest: Codable, Sendable {
    public static let currentVersion = 1

    public enum Command: Codable, Sendable, Equatable {
        case setRunning(Bool)
        case stopRun(node: NodeID, run: RunID)
        case stopPreview(run: RunID)
        case rescan
        case baseline
        case verifyChain
        case changeSettings([HarnessSettingEdit])
        case named(String, arguments: Data)

        var auditSummary: String {
            switch self {
            case .setRunning(let running): running ? "Run" : "Pause"
            case .stopRun(let node, let run): "stop run \(run) on \(node)"
            case .stopPreview(let run): "stop preview \(run)"
            case .rescan: "rescan"
            case .baseline: "baseline"
            case .verifyChain: "verify chain"
            case .changeSettings: "change settings"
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

    public init(id: UUID, outcome: Outcome) {
        self.id = id
        self.outcome = outcome
    }
}

/// One per running harness. Keeps read-only replies and rejections until the harness restarts.
public actor HarnessRequestHandler {
    private typealias Answer = (actor: Participant, outcome: HarnessReply.Outcome)

    private struct NamedCommand {
        let recorded: Bool
        let perform: @Sendable (Data, String) async -> HarnessReply.Outcome
    }

    private let ledger: Ledger
    private let perform: @Sendable (HarnessRequest.Command, String) async -> HarnessReply.Outcome
    private let didRecordRunState: @Sendable (Bool) async -> Void
    private var settings: HarnessSettings
    private var pendingSettingsChange: Task<HarnessReply.Outcome, Never>?
    private var pendingRunChange: Task<HarnessReply.Outcome, Never>?
    private var namedCommands: [String: NamedCommand] = [:]
    private var replies: [UUID: Task<Answer, Never>] = [:]
    private var acceptsRequests = true

    public init(ledger: Ledger,
                perform: @escaping @Sendable (HarnessRequest.Command, String) async -> HarnessReply.Outcome) {
        self.ledger = ledger
        self.perform = perform
        self.settings = HarnessSettings()
        self.didRecordRunState = { _ in }
    }

    public init(ledger: Ledger, settings: HarnessSettings,
                operation: @escaping @Sendable (HarnessRequest.Command, Participant) async -> HarnessReply.Outcome) {
        self.init(ledger: ledger, settings: settings, didRecordRunState: { _ in }, operation: operation)
    }

    public init(ledger: Ledger, settings: HarnessSettings,
                didRecordRunState: @escaping @Sendable (Bool) async -> Void,
                operation: @escaping @Sendable (HarnessRequest.Command, Participant) async -> HarnessReply.Outcome) {
        self.ledger = ledger
        self.settings = settings
        self.perform = { command, person in await operation(command, .human(person)) }
        self.didRecordRunState = didRecordRunState
    }

    public func currentSettings() -> HarnessSettings { settings }

    /// Drains requests before the owner releases or replaces this ledger.
    public func close() async {
        acceptsRequests = false
        for answer in replies.values { _ = await answer.value }
    }

    public func registerReadOnly(_ name: String,
                                 perform: @escaping @Sendable (Data, String) async -> HarnessReply.Outcome) {
        namedCommands[name] = NamedCommand(recorded: false, perform: perform)
    }

    public func registerRecorded(_ name: String,
                                 perform: @escaping @Sendable (Data, String) async -> HarnessReply.Outcome) {
        namedCommands[name] = NamedCommand(recorded: true, perform: perform)
    }

    public func handle(_ request: HarnessRequest) async -> HarnessReply {
        guard acceptsRequests else {
            return HarnessReply(id: request.id, outcome: .rejected("The harness is closing or reopening. Try again when it is available."))
        }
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
        if let record = await ledger.requestRecord(id: request.id) {
            switch record.event.kind {
            case .requestRecorded(_, _, let result): return (record.event.by, .result(result))
            case .settingsChanged: return (record.event.by, .result(Data()))
            default: break
            }
        }
        return (request.actor, await execute(request, person: person))
    }

    private func execute(_ request: HarnessRequest, person: String) async -> HarnessReply.Outcome {
        switch request.command {
        case .named(let name, let arguments):
            guard let command = namedCommands[name] else { return .rejected("Unknown request command '\(name)'.") }
            if command.recorded {
                return await executeRecorded(request) { await command.perform(arguments, person) }
            }
            return await command.perform(arguments, person)
        case .changeSettings(let edits):
            // A ledger write suspends the actor; queue edits so none validate against an uncommitted basis.
            let previous = pendingSettingsChange
            let task = Task {
                if let previous { _ = await previous.value }
                return await applySettings(edits, request: request)
            }
            pendingSettingsChange = task
            return await task.value
        case .setRunning:
            let previous = pendingRunChange
            let task = Task {
                if let previous { _ = await previous.value }
                return await executeRecorded(request) { await perform(request.command, person) }
            }
            pendingRunChange = task
            return await task.value
        case .stopRun, .stopPreview, .rescan, .baseline, .verifyChain:
            return await executeRecorded(request) { await perform(request.command, person) }
        }
    }

    private func executeRecorded(_ request: HarnessRequest,
                                 operation: () async -> HarnessReply.Outcome) async -> HarnessReply.Outcome {
        if request.command != .verifyChain {
            do { try await ledger.checkWritable() }
            catch { return .rejected("The command was not run: \(error).") }
        }
        let outcome = await operation()
        guard case .result(let result) = outcome else { return outcome }
        if request.command == .verifyChain {
            // Verification can discover a new break; report it even though it prevents an audit write.
            do { try await ledger.checkWritable() }
            catch { return outcome }
        }
        do {
            try await ledger.append([LedgerEvent(node: nil, by: request.actor,
                kind: .requestRecorded(id: request.id, command: request.command, result: result))])
            try await ledger.synchronize()
        } catch {
            return .rejected("The command ran, but its request record could not be saved: \(error). "
                             + "Check the ledger before submitting a new request.")
        }
        if case .setRunning(let running) = request.command { await didRecordRunState(running) }
        return outcome
    }

    private func applySettings(_ edits: [HarnessSettingEdit], request: HarnessRequest) async -> HarnessReply.Outcome {
        var proposed = settings
        var changes: [SettingsAuditChange] = []
        var names: Set<String> = []
        do throws(HarnessSettingEdit.Rejection) {
            for edit in edits {
                guard names.insert(edit.name).inserted else {
                    return .rejected("\(edit.name) appears twice. Submit one edit per setting.")
                }
                for change in try edit.applyChanges(to: &proposed) {
                    guard !changes.contains(where: { $0.settingName == change.settingName }) else {
                        throw HarnessSettingEdit.Rejection(reason: "\(change.settingName) appears twice. Submit one edit per setting.")
                    }
                    changes.append(change)
                }
            }
        } catch {
            return .rejected(error.reason)
        }
        guard !changes.isEmpty else { return .rejected("No settings changed. Submit at least one changed value.") }

        do {
            // The audit doubles as the replay record; don't write the request's unredacted command.
            try await ledger.append([LedgerEvent(node: nil, by: request.actor,
                kind: .settingsChanged(requestID: request.id, changes: changes))])
        } catch {
            return .rejected("Settings were not changed because the ledger could not record the edit: \(error).")
        }
        settings = proposed
        do {
            try await ledger.synchronize()
        } catch {
            return .rejected("Settings changed, but the ledger could not synchronize the audit: \(error). "
                             + "Check the ledger before submitting a new request.")
        }
        return .result(Data())
    }
}
