import AgentOSCore
import Foundation

/// A tracker as people use it through the app: tickets to list, label, comment on, create and edit. The
/// harness itself only sees it through `adapter`.
public protocol TicketBoard: HarnessTicketActions {
    /// For people, e.g. "Local tracker" or "GitHub Issues: owner/name".
    var name: String { get }
    /// What the reconciler reads signals from and writes back to.
    var adapter: any TrackerAdapter { get }

    func tickets() async -> [Ticket]
    func ticket(_ key: String) async -> Ticket?
    func boardColumn(for key: String) async -> String?
}

extension TicketBoard {
    public func ticket(_ key: String) async -> Ticket? {
        await tickets().first { $0.key == key }
    }

    public func boardColumn(for key: String) async -> String? {
        guard let status = await ticket(key)?.status else { return nil }
        return status == "Catch-up conflict" ? "Needs human" : status
    }
}

extension LocalTracker: TicketBoard {
    public nonisolated var name: String { "Local tracker" }
    public nonisolated var adapter: any TrackerAdapter { LocalTrackerAdapter(tracker: self) }

    public func newTicket(title: String, description: String, acceptanceCriteria: [String], blockedBy: [String],
                          by author: Participant) -> Ticket? {
        createTicket(title: title, description: description, acceptanceCriteria: acceptanceCriteria, blockedBy: blockedBy, by: author)
    }

    public func takeProblems() -> [String] { [] }
}
