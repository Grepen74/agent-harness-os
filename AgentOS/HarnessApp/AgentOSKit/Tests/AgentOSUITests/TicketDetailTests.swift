import AgentOSCore
import AgentOSTestSupport
import Foundation
import SwiftUI
import Testing
@testable import AgentOSUI

struct TicketDetailTests {
    @MainActor @Test func ticketTextIsRenderedAsMarkdown() throws {
        var ticket = Ticket(key: "GH-130", title: "Benchmark entries",
                            description: "As a person changing the harness, I want **benchmarks** from past work.",
                            acceptanceCriteria: ["`agentos bench add` adds an entry"], createdBy: .human("Ann"))
        ticket.comments = [Comment(author: .reconciler, text: "🌳 Broken down.\nThen add harness:build.")]
        let detail = TicketDetail(ticket: ticket) {}.environment(HarnessViewModel())
        let image = try RenderedUI.image(of: detail, size: CGSize(width: 700, height: 600))
        let lines = try RenderedUI.text(in: image)
        let text = lines.joined(separator: "\n")
        if let dir = ProcessInfo.processInfo.environment["AGENTOS_UI_EVIDENCE"] {
            try RenderedUI.png(image).write(to: URL(fileURLWithPath: dir).appendingPathComponent("ticket-detail.png"))
        }

        #expect(RenderedUI.shows("I want benchmarks from past work", in: text))
        #expect(!text.contains("**"))
        #expect(RenderedUI.shows("agentos bench add adds an entry", in: text))
        #expect(!text.contains("`"))
        // A single line break in a comment stays a line break, as on GitHub.
        #expect(lines.contains { $0.contains("Broken down.") && !$0.contains("Then add") })
    }
}
