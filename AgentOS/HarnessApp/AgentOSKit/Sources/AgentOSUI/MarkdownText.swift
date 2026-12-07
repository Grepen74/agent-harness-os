import MarkdownUI
import SwiftUI

/// Ticket text (descriptions, criteria, comments) rendered as GitHub-flavoured Markdown. Single line breaks are kept,
/// as GitHub shows them in issues and comments, so plain harness comments read as written.
struct MarkdownText: View {
    let markdown: String
    var fontSize: CGFloat = 13

    init(_ markdown: String, fontSize: CGFloat = 13) {
        self.markdown = markdown
        self.fontSize = fontSize
    }

    var body: some View {
        Markdown(markdown)
            .markdownTheme(.gitHub.text {
                ForegroundColor(.primary)
                BackgroundColor(nil)
                FontSize(fontSize)
            })
            .markdownSoftBreakMode(.lineBreak)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
