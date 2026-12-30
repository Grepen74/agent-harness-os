import Foundation
import SwiftUI

/// A page of the app's help, written as Markdown in `Sources/AgentOSUI/Help`.
public struct HelpTopic: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String

    public static let benchmarks = HelpTopic(id: "benchmarks", title: "Running benchmarks")
    public static let lessons = HelpTopic(id: "lessons", title: "Finding recurring problems")
    public static let pinnedWorkflow = HelpTopic(id: "pinned-workflow", title: "Pinned workflow settings")

    /// Every help page, in the order the help window lists them.
    public static let all = [benchmarks, lessons, pinnedWorkflow]

    /// The page's Markdown, bundled with this module.
    public var markdown: String {
        guard let url = Bundle.module.url(forResource: id, withExtension: "md", subdirectory: "Help"),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return "# \(title)\n\nThis help page is missing from the app." }
        return text
    }
}

/// The help window: topics on the left, the selected page rendered as Markdown on the right.
public struct HelpView: View {
    @State private var selection: HelpTopic?

    public init(topic: HelpTopic = .benchmarks) {
        _selection = State(initialValue: topic)
    }

    public var body: some View {
        NavigationSplitView {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(HelpTopic.all) { topic in
                        topicRow(topic)
                    }
                }
                .padding(10)
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 200)
        } detail: {
            if let selection {
                ScrollView {
                    MarkdownText(selection.markdown, fontSize: 14, keepsLineBreaks: false)
                        .padding(24)
                        .frame(maxWidth: 820, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(selection)
            } else {
                Text("Choose a topic").foregroundStyle(.secondary)
            }
        }
    }

    private func topicRow(_ topic: HelpTopic) -> some View {
        let selected = topic == selection
        return Button { selection = topic } label: {
            Text(topic.title)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
