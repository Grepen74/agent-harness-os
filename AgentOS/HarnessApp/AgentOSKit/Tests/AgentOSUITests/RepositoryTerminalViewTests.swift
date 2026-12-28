import AgentOSCore
import AgentOSTestSupport
@testable import AgentOSUI
import AppKit
import SwiftTerm
import SwiftUI
import Testing

/// The terminal pane emulates xterm, so full-screen programs such as Copilot CLI draw and read keys correctly.
@Suite @MainActor
struct RepositoryTerminalViewTests {
    @Test func fullScreenOutputLandsWhereTheProgramPutsTheCursor() throws {
        let shell = FakeTerminal()
        let window = Self.window(showing: shell)
        defer { window.close() }

        shell.emit("old status line\r\n\u{1B}[2J\u{1B}[3;5Hboxed\u{1B}[1;1Htop\u{1B}[2;1Hgone\r\u{1B}[2K")

        let screen = try (0..<3).map { try line($0, of: shell) }
        #expect(screen == ["top", "", "    boxed"])
    }

    @Test func theCursorIsDrawnWhereTheProgramPutsIt() async throws {
        let shell = FakeTerminal()
        let window = Self.window(showing: shell)
        defer { window.close() }
        let view = RepositoryTerminalView.view(for: shell)

        shell.emit("\u{1B}[3;5H")

        try await eventually("The caret moves to row 3, column 5") {
            let caret = view.caretFrame
            return caret.width > 0 && abs(caret.minX - 4 * caret.width) < 1
                && abs(view.bounds.height - caret.maxY - 2 * caret.height) < 1
        }
        #expect(view.subviews.contains { $0.frame == view.caretFrame && !$0.isHidden })
    }

    @Test func arrowKeysFollowTheCursorKeyModeTheProgramAsksFor() throws {
        let shell = FakeTerminal()
        let window = Self.window(showing: shell)
        defer { window.close() }
        let view = RepositoryTerminalView.view(for: shell)

        try press(upArrowIn: view, window: window)
        shell.emit("\u{1B}[?1h")
        try press(upArrowIn: view, window: window)

        #expect(shell.input == Array("\u{1B}[A\u{1B}OA".utf8))
    }

    @Test func theShellIsToldThePanesSizeInCharacterCells() throws {
        let shell = FakeTerminal()
        let window = Self.window(showing: shell, size: CGSize(width: 900, height: 400))
        defer { window.close() }
        let initial = try #require(shell.sizes.last)

        window.setContentSize(CGSize(width: 450, height: 200))
        window.contentView?.layoutSubtreeIfNeeded()

        let resized = try #require(shell.sizes.last)
        #expect(resized.columns < initial.columns && resized.rows < initial.rows)
        let terminal = RepositoryTerminalView.view(for: shell).getTerminal()
        #expect(resized.columns == terminal.cols && resized.rows == terminal.rows)
    }

    @Test func theShellOpensAtThePanesSizeSoLayoutDoesNotResizeItWhileItStarts() throws {
        _ = NSApplication.shared
        let shell = FakeTerminal()
        let host = NSHostingView(rootView: RepositoryInspectorPane(selection: .constant(.terminal), terminal: shell)
            .environment(HarnessViewModel()).frame(width: 700, height: 300))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 300), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        let start = try #require(shell.events.firstIndex(of: "start"), "Showing the Terminal tab starts the shell")
        let opened = try #require(shell.events[..<start].last { $0 != "start" }, "The shell is sized before it starts")
        #expect(shell.events[start...].allSatisfy { $0 == "start" || $0 == opened })
        let terminal = RepositoryTerminalView.view(for: shell).getTerminal()
        #expect(opened == "\(terminal.cols)x\(terminal.rows)")
        #expect(terminal.cols > 40 && terminal.rows > 10)
    }

    @Test func switchingTabsShowsTheSameScreenWithoutReplayingOutput() {
        let shell = FakeTerminal()
        let first = RepositoryTerminalView.view(for: shell)

        #expect(RepositoryTerminalView.view(for: shell) === first)
        #expect(shell.attachments == 1)
    }

    private static func window(showing shell: FakeTerminal, size: CGSize = CGSize(width: 640, height: 320)) -> NSWindow {
        _ = NSApplication.shared
        let view = RepositoryTerminalView.view(for: shell)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        return window
    }

    private func line(_ row: Int, of shell: FakeTerminal) throws -> String {
        let terminal = RepositoryTerminalView.view(for: shell).getTerminal()
        let text = try #require(terminal.getLine(row: row)).translateToString(trimRight: true)
        return text.replacingOccurrences(of: "\0", with: " ")
    }

    private func press(upArrowIn view: NSView, window: NSWindow) throws {
        let arrow = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: arrow,
            charactersIgnoringModifiers: arrow, isARepeat: false, keyCode: 126))
        view.keyDown(with: key)
    }
}

@MainActor
private final class FakeTerminal: RepositoryTerminal {
    private var receiver: (@MainActor ([UInt8]) -> Void)?
    private(set) var input: [UInt8] = []
    private(set) var sizes: [(columns: Int, rows: Int)] = []
    private(set) var attachments = 0
    /// "start" and "<columns>x<rows>" in the order they happened.
    private(set) var events: [String] = []

    func emit(_ text: String) { receiver?(Array(text.utf8)) }

    func start() throws { events.append("start") }
    func send(_ text: String) throws { input += Array(text.utf8) }
    func send(bytes: [UInt8]) throws { input += bytes }
    func paste() throws {}
    func drop(fileURLs: [URL]) throws {}
    func attachOutput(_ receive: @escaping @MainActor ([UInt8]) -> Void) {
        attachments += 1
        receiver = receive
    }
    func resize(columns: Int, rows: Int) {
        sizes.append((columns, rows))
        events.append("\(columns)x\(rows)")
    }
    var displayedText: String { "" }
    func close() {}
}
