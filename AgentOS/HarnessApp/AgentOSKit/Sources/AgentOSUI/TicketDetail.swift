import AgentOSCore
import SwiftUI

/// The selected ticket in the tracker: what it asks for, its labels, and the conversation on it.
struct TicketDetail: View {
    @Environment(HarnessViewModel.self) private var model
    let ticket: Ticket
    let edit: () -> Void
    @State private var draft = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                labels
                section("Description") {
                    if ticket.description.isEmpty {
                        Text("No description").foregroundStyle(.secondary)
                    } else {
                        MarkdownText(ticket.description)
                    }
                }
                section("Acceptance criteria") {
                    if ticket.acceptanceCriteria.isEmpty {
                        Text("None").foregroundStyle(.secondary)
                    }
                    ForEach(Array(ticket.acceptanceCriteria.enumerated()), id: \.offset) { _, criterion in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                            MarkdownText(criterion)
                        }
                    }
                }
                if !ticket.blockedBy.isEmpty {
                    section("Needs from other systems") {
                        HStack {
                            ForEach(ticket.blockedBy, id: \.self) { key in
                                Text(key).monospaced().font(.caption)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(.quaternary, in: Capsule())
                            }
                        }
                    }
                }
                section("Activity") {
                    ForEach(ticket.comments) { comment in
                        CommentCard(comment: comment)
                    }
                    HStack {
                        TextField("Comment as \(model.you)…", text: $draft)
                            .textFieldStyle(.roundedBorder)
                        Button("Post") {
                            let text = draft
                            draft = ""
                            Task { await model.comment(text, on: ticket.key) }
                        }
                        .disabled(draft.isEmpty)
                    }
                }
            }
            .padding(16)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(ticket.key).monospaced().foregroundStyle(.secondary)
            Text(ticket.title).font(.title2.bold()).textSelection(.enabled)
            Spacer()
            Button("Edit", action: edit)
        }
    }

    private var labels: some View {
        HStack {
            ForEach(ticket.labels, id: \.name) { label in
                HStack(spacing: 4) {
                    Image(systemName: label.setBy.icon)
                    Text(label.name)
                    Button { Task { await model.removeLabel(label.name, from: ticket.key) } } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                }
                .font(.caption).padding(.horizontal, 6).padding(.vertical, 3)
                .background(label.name.hasPrefix("harness:") ? Color.accentColor.opacity(0.2) : Color.yellow.opacity(0.25), in: Capsule())
                .help("Set by \(label.setBy.label)")
            }
            Menu("Add label") {
                Section("Signals to the harness") {
                    ForEach(model.signals, id: \.self) { command in
                        Button(command.label) { Task { await model.addLabel(command.label, to: ticket.key) } }
                    }
                }
                if let extra = model.extraLabels {
                    Section(extra.title) {
                        ForEach(extra.names, id: \.self) { name in
                            Button(name) { Task { await model.addLabel(name, to: ticket.key) } }
                        }
                    }
                }
            }
            .fixedSize()
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content()
        }
    }
}

/// One comment on a ticket: who wrote it, when, and its text as Markdown.
private struct CommentCard: View {
    let comment: Comment

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(comment.author.label, systemImage: comment.author.icon).font(.caption.bold())
                Spacer()
                Text(comment.at.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if comment.writeAccess == .denied {
                Text("Ignored: from someone without write access")
                    .font(.caption).foregroundStyle(.secondary)
            }
            MarkdownText(comment.text)
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}
