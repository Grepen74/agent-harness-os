import AgentOSCore
import AgentOSTestSupport
import Foundation
import SwiftUI
import Testing
@testable import AgentOSUI

struct TicketEditorTests {
    @MainActor @Test func editingATicketShowsLongCriteriaOnWideLines() throws {
        let ticket = Ticket(key: "GH-130", title: "Turn a past requirement into a benchmark entry",
                            description: "As a person changing the harness, I want to turn a past requirement into a benchmark entry.",
                            acceptanceCriteria: ["agentos bench add adds an entry to the set file with the repo"],
                            blockedBy: ["GH-94", "GH-7"], createdBy: .human("Ann"))
        let editor = TicketEditor(mode: .edit(ticket)).environment(HarnessViewModel())
        let image = try RenderedUI.image(of: editor, size: CGSize(width: 680, height: 700))
        let text = try RenderedUI.text(in: image).joined(separator: "\n")
        if let dir = ProcessInfo.processInfo.environment["AGENTOS_UI_EVIDENCE"] {
            try RenderedUI.png(image).write(to: URL(fileURLWithPath: dir).appendingPathComponent("ticket-editor.png"))
        }

        #expect(RenderedUI.shows("Edit ticket", in: text))
        #expect(RenderedUI.shows("GH-130", in: text))
        #expect(RenderedUI.shows("adds an entry to the set file with the repo", in: text))
    }
}
