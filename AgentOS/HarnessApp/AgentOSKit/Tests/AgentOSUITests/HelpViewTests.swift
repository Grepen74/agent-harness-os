import AgentOSTestSupport
import Foundation
import SwiftUI
import Testing
@testable import AgentOSUI

struct HelpViewTests {
    @Test func theBenchmarkHelpPageIsBundledWithTheApp() {
        let page = HelpTopic.benchmarks.markdown
        #expect(page.contains("agentos bench <set.json> --out"))
        #expect(page.contains("Completed unattended"))
    }

    @MainActor @Test func theHelpWindowListsTopicsAndRendersTheBenchmarkGuide() throws {
        let image = try RenderedUI.image(of: HelpView(), size: CGSize(width: 1000, height: 700))
        let text = try RenderedUI.text(in: image).joined(separator: "\n")
        if let dir = ProcessInfo.processInfo.environment["AGENTOS_UI_EVIDENCE"] {
            try RenderedUI.png(image).write(to: URL(fileURLWithPath: dir).appendingPathComponent("help-benchmarks.png"))
        }

        #expect(RenderedUI.shows("Running benchmarks", in: text))
        #expect(RenderedUI.shows("Running harness benchmarks", in: text))
        #expect(RenderedUI.shows("What you need", in: text))
        #expect(!text.contains("##"))
    }
}
