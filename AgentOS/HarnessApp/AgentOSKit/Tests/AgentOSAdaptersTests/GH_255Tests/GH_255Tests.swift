// API: HelpView() lists HelpTopic.all in the app's Help window. A topic's title
// identifies it in the list, and its markdown supplies the page shown on selection.
// Criterion 1 and parent criterion 7 (README coverage of the command, report, known file,
// and benchmark-backed pull request workflow) are reviewed in the implementation diff.

import AgentOSTestSupport
import AgentOSUI
import SwiftUI
import Testing

@Suite struct GH_255Tests {
    private static let lessonsTitle = "Finding recurring problems"

    @MainActor @Test func theHelpWindowListsFindingRecurringProblems() throws {
        let text = try RenderedUI.text(of: HelpView(), size: CGSize(width: 1000, height: 760))
        #expect(RenderedUI.shows(Self.lessonsTitle, in: text), "Help window text:\n\(text)")
    }

    @Test func theLessonsHelpExplainsRunningReadingMarkingAndPromotingLessons() throws {
        let topic = try #require(HelpTopic.all.first { $0.title == Self.lessonsTitle },
                                 "The Help window must offer the lessons guide.")
        let page = topic.markdown.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")

        #expect(page.contains("agentos lessons") && page.contains("--out"),
                "Show how to run the lessons command and write a report.")
        #expect(page.contains("report") && page.contains("confidence")
                && (page.contains("evidence") || page.contains("examples")),
                "Explain the evidence and confidence a reader finds in the report.")
        #expect(page.contains("--known") && page.contains("promoted") && page.contains("rejected"),
                "Explain how the known file records both decisions.")
        #expect(page.contains("rule") && page.contains("pull request"),
                "Explain how a person turns a lesson into a rule through a pull request.")
    }
}
