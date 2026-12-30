import Foundation

public protocol HarnessClientConnection: HarnessLedgerRefreshSource {
    func snapshot() async -> HarnessClientSnapshot
    /// Reads run output at a byte offset, not a text or line offset.
    func liveOutput(node: NodeID, run: RunID, from offset: UInt64) async throws -> HarnessClientLiveOutput
    func evidenceContents(_ reference: HarnessClientEvidenceReference) async throws -> Data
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
