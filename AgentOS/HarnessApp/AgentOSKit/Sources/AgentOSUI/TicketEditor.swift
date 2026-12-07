import AgentOSCore
import SwiftUI

/// Sheet for creating or editing a ticket. Labels sit above full-width fields so long text has room.
struct TicketEditor: View {
    enum Mode: Identifiable {
        case new
        case edit(Ticket)
        var id: String { if case .edit(let ticket) = self { ticket.key } else { "new" } }
    }

    @Environment(HarnessViewModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let mode: Mode
    @State private var title = ""
    @State private var description = ""
    @State private var criteria = ""
    @State private var blockedBy = ""

    init(mode: Mode) {
        self.mode = mode
        if case .edit(let ticket) = mode {
            _title = State(initialValue: ticket.title)
            _description = State(initialValue: ticket.description)
            _criteria = State(initialValue: ticket.acceptanceCriteria.joined(separator: "\n"))
            _blockedBy = State(initialValue: ticket.blockedBy.joined(separator: ", "))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    field("Title") {
                        TextField("A short summary", text: $title)
                            .textFieldStyle(.roundedBorder)
                            .font(.title3)
                    }
                    field("Description", hint: "The why: who needs this and what it gives them.") {
                        textArea($description, minHeight: 90)
                    }
                    field("Acceptance criteria", hint: "One per line. Each becomes a check the tests prove.") {
                        textArea($criteria, minHeight: 160)
                    }
                    field("Needs from other systems", hint: "Comma-separated ticket keys, e.g. BACKEND-42, GH-7.") {
                        TextField("None", text: $blockedBy)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .controlSize(.large)
            .padding(16)
        }
        .frame(minWidth: 560, idealWidth: 680, maxWidth: .infinity,
               minHeight: 520, idealHeight: 700, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "ticket").font(.title2).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                switch mode {
                case .new:
                    Text("New ticket").font(.title2.bold())
                case .edit(let ticket):
                    Text("Edit ticket").font(.title2.bold())
                    Text(ticket.key).monospaced().foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    private func field<Content: View>(_ label: String, hint: String? = nil,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.headline)
            if let hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
            content()
        }
    }

    private func textArea(_ text: Binding<String>, minHeight: CGFloat) -> some View {
        TextEditor(text: text)
            .font(.body)
            .scrollContentBackground(.hidden)
            .padding(6)
            .frame(minHeight: minHeight)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
    }

    private func save() {
        let lines = criteria.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let refs = blockedBy.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        Task {
            switch mode {
            case .new: await model.createTicket(title: title, description: description, criteria: lines, blockedBy: refs)
            case .edit(let ticket): await model.edit(ticket.key, title: title, description: description, criteria: lines, blockedBy: refs)
            }
        }
        dismiss()
    }
}
