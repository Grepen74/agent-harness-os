import MarkdownUI
import SwiftUI

/// Ticket text (descriptions, criteria, comments) rendered as GitHub-flavoured Markdown. Single line breaks are kept,
/// as GitHub shows them in issues and comments, so plain harness comments read as written. Documents wrapped at a
/// fixed width, such as help pages, pass `keepsLineBreaks: false` to flow their paragraphs.
struct MarkdownText: View {
    let markdown: String
    var fontSize: CGFloat = 13
    var keepsLineBreaks = true

    init(_ markdown: String, fontSize: CGFloat = 13, keepsLineBreaks: Bool = true) {
        self.markdown = markdown
        self.fontSize = fontSize
        self.keepsLineBreaks = keepsLineBreaks
    }

    var body: some View {
        Markdown(markdown)
            .markdownTheme(.gitHub.text {
                ForegroundColor(.primary)
                BackgroundColor(nil)
                FontSize(fontSize)
            })
            .markdownSoftBreakMode(keepsLineBreaks ? .lineBreak : .space)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
