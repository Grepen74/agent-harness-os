import AgentOSCore
import SwiftUI

/// What humans see: a plain issue tracker. The harness only reads labels set by humans and writes
/// comments and statuses back (doc 03, doc 05).
public struct TrackerPane: View {
    @Environment(HarnessViewModel.self) private var model
    @State private var selection: String?
    @State private var editor: TicketEditor.Mode?
    @State private var showDoneTickets: Bool

    /// `showingDone` is where the **Show Done items** toggle starts.
    public init(showingDone: Bool = false) {
        _showDoneTickets = State(initialValue: showingDone)
    }

    public var body: some View {
        VSplitView {
            VStack(alignment: .trailing, spacing: 0) {
                HStack {
                    PaneHeader(title: "Tracker", subtitle: "Humans work here. Labels are the signals.")
                    Button { editor = .new } label: { Image(systemName: "plus") }.padding(.trailing, 12).help("New ticket")
                }
                List(treeOrdered, id: \.ticket.key, selection: $selection) { ticket, depth in
                    HStack {
                        Text(ticket.key).monospaced().foregroundStyle(.secondary)
                        Text(ticket.title).lineLimit(1)
                        Spacer()
                        Text(model.state.node(forTicket: ticket.key).map {
                            $0.pullRequestState == nil ? ticket.status : model.state.appStatus(of: $0)
                        }
                             ?? ticket.status).font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                    .padding(.leading, CGFloat(depth) * 16)
                    .tag(ticket.key)
                }
                Toggle("Show Done items", isOn: $showDoneTickets)
                    .padding()
            }
            .frame(minHeight: 180, maxHeight: .infinity)

            Group {
                if let ticket = model.ticket(selection) {
                    TicketDetail(ticket: ticket) { editor = .edit(ticket) }
                } else {
                    ContentUnavailableView("No ticket selected", systemImage: "ticket",
                                           description: Text("Create a ticket with +."))
                }
            }
            .frame(minHeight: 260, maxHeight: .infinity)
        }
        .sheet(item: $editor) { TicketEditor(mode: $0) }
    }

    private var treeOrdered: [(ticket: Ticket, depth: Int)] {
        Self.treeOrdered(model.tickets.filter {
            guard showDoneTickets != true else { return true }
            return $0.status != "Done"
        })
    }

    /// Depth-first: each ticket directly followed by its children, so a breakdown stays under its parent.
    /// Siblings are in key order, numbers compared as numbers (GH-9 before GH-10).
    static func treeOrdered(_ tickets: [Ticket]) -> [(ticket: Ticket, depth: Int)] {
        let tickets = tickets.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        let keys = Set(tickets.map(\.key))
        let children = Dictionary(grouping: tickets) { $0.parentKey }
        func walk(_ parent: String?, _ depth: Int) -> [(ticket: Ticket, depth: Int)] {
            (children[parent] ?? []).flatMap { [($0, depth)] + walk($0.key, depth + 1) }
        }
        // Tickets whose parent is unknown are treated as roots so nothing disappears.
        let orphans = tickets.filter { $0.parentKey.map { !keys.contains($0) } ?? false }
        return walk(nil, 0) + orphans.flatMap { [($0, 0)] + walk($0.key, 1) }
    }
}

#Preview {
    TrackerPane()
        .environment(HarnessViewModel())
}
