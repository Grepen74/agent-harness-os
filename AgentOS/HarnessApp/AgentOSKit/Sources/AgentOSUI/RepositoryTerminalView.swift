import AgentOSCore
import AppKit
@preconcurrency import SwiftTerm

/// The xterm emulator for a repository's shell. One view per shell lives as long as the shell, so switching
/// inspector tabs keeps the screen, scrollback and selection.
final class RepositoryTerminalView: TerminalView {
    private static let views = NSMapTable<AnyObject, RepositoryTerminalView>(keyOptions: .weakMemory,
                                                                           valueOptions: .strongMemory)

    static func view(for terminal: any RepositoryTerminal) -> RepositoryTerminalView {
        if let view = views.object(forKey: terminal) { return view }
        let view = RepositoryTerminalView(terminal: terminal)
        views.setObject(view, forKey: terminal)
        return view
    }

    private weak var shell: (any RepositoryTerminal)?
    /// Shows why input couldn't reach the shell, or clears that message (nil).
    var report: ((String?) -> Void)?
    private var scrollAccumulator: CGFloat = 0

    private init(terminal: any RepositoryTerminal) {
        shell = terminal
        super.init(frame: .zero, font: .monospacedSystemFont(ofSize: 13, weight: .regular))
        terminalDelegate = self
        optionAsMetaKey = false
        setAccessibilityIdentifier("repository-terminal-input")
        setAccessibilityLabel("Repository terminal")
        registerForDraggedTypes([.fileURL])
        terminal.attachOutput { [weak self] bytes in self?.feed(byteArray: bytes[...]) }
    }

    /// Gives the emulator the pane's size before its shell starts, so the shell opens at that size and the
    /// pane's first layout doesn't resize it. Resizing zsh while it draws its first prompt can leave it waiting
    /// for its output to drain until the next resize.
    static func prepare(_ terminal: any RepositoryTerminal, for size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let view = view(for: terminal)
        view.setFrameSize(size)
        let cells = view.getTerminal()
        terminal.resize(columns: cells.cols, rows: cells.rows)
    }

    required init?(coder: NSCoder) { nil }

    private var scrollMonitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
        guard let window else { return }
        window.makeFirstResponder(self)
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.window,
                  self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
            return self.scroll(with: event) ? nil : event
        }
    }

    private func perform(_ message: String, _ action: (any RepositoryTerminal) throws -> Void) {
        guard let shell else { return }
        do {
            try action(shell)
            report?(nil)
        } catch {
            report?("\(message): \(error.localizedDescription)")
        }
    }

    // MARK: Paste and drop

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let shortcutModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        if window?.firstResponder === self,
           event.modifierFlags.intersection(shortcutModifiers) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "v" {
            paste(self)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Pastes text, images (saved as PNG files) and copied files (as their quoted paths) through the shell.
    override func paste(_ sender: Any) {
        perform("Could not paste into the terminal") { try $0.paste() }
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)) { return shell != nil }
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
        var dropped = false
        perform("Could not insert dropped files") {
            try $0.drop(fileURLs: files)
            dropped = true
        }
        return dropped
    }

    // MARK: Scrolling

    /// Scrolls by trackpad as well as mouse wheel, and lets full-screen programs (such as Copilot CLI on the
    /// alternate screen) scroll their own content, as copilot-sidekick's terminal does.
    /// Returns whether the event was handled here; otherwise SwiftTerm handles it.
    private func scroll(with event: NSEvent) -> Bool {
        let upward: Bool
        if event.hasPreciseScrollingDeltas {
            guard event.scrollingDeltaY != 0 else { return false }
            scrollAccumulator += event.scrollingDeltaY
            guard abs(scrollAccumulator) >= 10 else { return true }
            upward = scrollAccumulator > 0
            scrollAccumulator = 0
        } else {
            guard event.deltaY != 0 else { return false }
            upward = event.deltaY > 0
            scrollAccumulator = 0
        }
        let terminal = getTerminal()
        if terminal.isCurrentBufferAlternate {
            if terminal.mouseMode != .off {
                let point = convert(event.locationInWindow, from: nil)
                let columns = max(1, terminal.cols), rows = max(1, terminal.rows)
                let column = min(max(0, Int(point.x / (bounds.width / CGFloat(columns)))), columns - 1)
                let row = min(max(0, Int((bounds.height - point.y) / (bounds.height / CGFloat(rows)))), rows - 1)
                terminal.sendEvent(buttonFlags: upward ? 64 : 65, x: column, y: row)
            } else {
                send(txt: upward ? "\u{1B}[5~" : "\u{1B}[6~")
            }
            return true
        }
        guard canScroll else { return false }
        if upward { scrollUp(lines: 1) } else { scrollDown(lines: 1) }
        return true
    }
}

extension RepositoryTerminalView: @preconcurrency TerminalViewDelegate {
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        perform("Could not send input") { try $0.send(bytes: Array(data)) }
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        shell?.resize(columns: newCols, rows: newRows)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()) {
            NSWorkspace.shared.open(url)
        }
    }
}
