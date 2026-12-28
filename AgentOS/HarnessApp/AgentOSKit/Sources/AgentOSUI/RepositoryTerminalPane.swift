import AgentOSCore
import AppKit
import SwiftUI

struct RepositoryTerminalPane: View {
    let terminal: any RepositoryTerminal
    let startFailure: String?
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 0) {
            TerminalSurface(text: terminal.displayedText, send: { input in
                perform("Could not send input") { try terminal.send(input) }
            }, paste: {
                perform("Could not paste into the terminal") { try terminal.paste() }
            }, drop: { files in
                perform("Could not insert dropped files") { try terminal.drop(fileURLs: files) }
            })
            if let failure = startFailure ?? failure {
                Text(failure).foregroundStyle(.secondary).padding(8)
            }
        }
    }

    @discardableResult
    private func perform(_ message: String, _ action: () throws -> Void) -> Bool {
        do {
            try action()
            failure = nil
            return true
        } catch {
            failure = "\(message): \(error.localizedDescription)"
            return false
        }
    }
}

private struct TerminalSurface: NSViewRepresentable {
    let text: String
    let send: (String) -> Void
    let paste: () -> Void
    let drop: ([URL]) -> Bool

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
        input.registerForDraggedTypes([.fileURL])
        scroll.documentView = input
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let input = scroll.documentView as? InputView else { return }
        input.send = send
        input.onPaste = paste
        input.onDrop = drop
        if input.string != text {
            let followingOutput = scroll.documentVisibleRect.maxY >= input.bounds.maxY - 2
            input.string = text
            if followingOutput { input.scrollRangeToVisible(NSRange(location: text.utf16.count, length: 0)) }
        }
    }

    private final class InputView: NSTextView {
        var send: ((String) -> Void)?
        var onPaste: (() -> Void)?
        var onDrop: (([URL]) -> Bool)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { window.makeFirstResponder(self) }
        }

        override func keyDown(with event: NSEvent) {
            if event.modifierFlags.contains(.command) {
                if !performKeyEquivalent(with: event) { super.keyDown(with: event) }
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

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let shortcutModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
            if window?.firstResponder === self,
               event.modifierFlags.intersection(shortcutModifiers) == .command,
               event.charactersIgnoringModifiers?.lowercased() == "v" {
                paste(nil)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }

        override func paste(_ sender: Any?) {
            onPaste?()
        }

        override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
            if item.action == #selector(paste(_:)) { return onPaste != nil }
            return super.validateUserInterfaceItem(item)
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            draggingUpdated(sender)
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            guard sender.draggingSourceOperationMask.contains(.copy),
                  sender.draggingPasteboard.types?.contains(.fileURL) == true else { return [] }
            return .copy
        }

        override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            draggingUpdated(sender) == .copy
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                    options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty else { return false }
            window?.makeFirstResponder(self)
            return onDrop?(files) == true
        }
    }
}
