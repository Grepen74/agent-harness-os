import AgentOSCore
import SwiftUI

/// The inspector's Terminal tab: an xterm emulator showing the repository's shell.
struct RepositoryTerminalPane: View {
    /// Space between the pane's leading edge and the terminal's text.
    static let leadingInset: CGFloat = 8

    let terminal: any RepositoryTerminal
    let startFailure: String?
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 0) {
            TerminalSurface(terminal: terminal, report: { failure = $0 })
                .padding(.leading, Self.leadingInset)
            if let failure = startFailure ?? failure {
                Text(failure).foregroundStyle(.secondary).padding(8)
            }
        }
    }
}

private struct TerminalSurface: NSViewRepresentable {
    let terminal: any RepositoryTerminal
    let report: (String?) -> Void

    func makeNSView(context: Context) -> RepositoryTerminalView {
        RepositoryTerminalView.view(for: terminal)
    }

    func updateNSView(_ view: RepositoryTerminalView, context: Context) {
        view.report = report
    }
}
