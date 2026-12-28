import AgentOSCore
import AppKit
import SwiftUI

struct RepositoryTerminalPane: View {
    let terminal: any RepositoryTerminal
    let startFailure: String?
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 0) {
            TerminalSurface(text: terminal.displayedText) { input in
                do { try terminal.send(input); failure = nil }
                catch { failure = "Could not send input: \(error.localizedDescription)" }
            }
            if let failure = startFailure ?? failure {
                Text(failure).foregroundStyle(.secondary).padding(8)
            }
        }
    }
}

private struct TerminalSurface: NSViewRepresentable {
    let text: String
    let send: (String) -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        let input = InputView(frame: scroll.contentView.bounds)
        input.autoresizingMask = [.width]
        input.isVerticallyResizable = true
        input.isEditable = false
        input.isRichText = false
        input.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        input.textContainerInset = NSSize(width: 8, height: 8)
        input.setAccessibilityIdentifier("repository-terminal-input")
        input.setAccessibilityLabel("Repository terminal")
        scroll.documentView = input
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let input = scroll.documentView as? InputView else { return }
        input.send = send
        if input.string != text {
            let followingOutput = scroll.documentVisibleRect.maxY >= input.bounds.maxY - 2
            input.string = text
            if followingOutput { input.scrollRangeToVisible(NSRange(location: text.utf16.count, length: 0)) }
        }
    }

    private final class InputView: NSTextView {
        var send: ((String) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { window.makeFirstResponder(self) }
        }

        override func keyDown(with event: NSEvent) {
            if event.modifierFlags.contains(.command) {
                super.keyDown(with: event)
                return
            }
            let input: String? = switch event.keyCode {
            case 36, 76: "\r"
            case 51: "\u{7F}"
            case 53: "\u{1B}"
            case 115: "\u{1B}[H"
            case 117: "\u{1B}[3~"
            case 119: "\u{1B}[F"
            case 123: "\u{1B}[D"
            case 124: "\u{1B}[C"
            case 125: "\u{1B}[B"
            case 126: "\u{1B}[A"
            default: event.characters
            }
            if let input, !input.isEmpty { send?(input) }
        }
    }
}
