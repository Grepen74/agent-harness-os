import Foundation

public protocol HarnessClientConnection: HarnessLedgerRefreshSource {
    func send(_ request: HarnessRequest) async -> HarnessReply
    func currentSettings() async -> HarnessSettings?
    func snapshot() async -> HarnessClientSnapshot
    /// Reads run output at a byte offset, not a text or line offset.
    func liveOutput(node: NodeID, run: RunID, from offset: UInt64) async throws -> HarnessClientLiveOutput
    func evidenceContents(_ reference: HarnessClientEvidenceReference) async throws -> Data
}

/// Ticket actions use the tracker's identity and permissions, not the harness request handler.
public protocol HarnessTicketActions: Sendable {
    func addLabel(_ name: String, to key: String, by who: Participant) async
    func removeLabel(_ name: String, from key: String) async
    func addComment(_ text: String, to key: String, by who: Participant) async
    func newTicket(title: String, description: String, acceptanceCriteria: [String], blockedBy: [String],
                   by author: Participant) async -> Ticket?
    func edit(_ key: String, title: String, description: String, acceptanceCriteria: [String], blockedBy: [String]) async
    func takeProblems() async -> [String]
}

public struct HarnessClientSnapshot: Sendable {
    /// The ledger position for catch-up is `state.asOf`.
    public let state: WorkingState
    public let tickets: [Ticket]
    public let evidence: [HarnessClientEvidenceReference]

    public init(state: WorkingState, tickets: [Ticket], evidence: [HarnessClientEvidenceReference]) {
        self.state = state
        self.tickets = tickets
        self.evidence = evidence
    }
}

public struct HarnessClientLiveOutput: Sendable {
    public let bytes: Data
    public let nextOffset: UInt64

    public init(bytes: Data, nextOffset: UInt64) {
        self.bytes = bytes
        self.nextOffset = nextOffset
    }
}

public struct HarnessClientEvidenceReference: Sendable, Hashable {
    public let node: NodeID
    public let check: String
    public let relativePath: String

    public init(node: NodeID, check: String, relativePath: String) {
        self.node = node
        self.check = check
        self.relativePath = relativePath
    }
}
