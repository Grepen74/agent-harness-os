// API: RepositoryInspectorPane accepts one window-owned RepositoryTerminalSession through the
// Core RepositoryTerminal protocol. The adapter takes the repository URL and launch environment,
// starts, accepts terminal input, exposes displayed text (including scrollback), and closes its
// shell and descendants. The focusable keyboard surface can be located by its AppKit accessibility
// identifier, "repository-terminal-input".
// Review in the diff: criterion 6 (README.md and AgentOS/HarnessApp/docs/real-repo-mode.md describe
// the Terminal tab and its working directory), and the app-only RepositoryView wiring: it hosts the
// inspector on the right (criterion 1), passes the launch environment and opened repository (2-3),
// retains one session for the window (4), and closes it on window teardown (5).

import AgentOSAdapters
import AgentOSTestSupport
import AgentOSUI
import AppKit
import Darwin
import SwiftUI
import Testing

@Suite @MainActor
struct GH_247Tests {
    @Test func repositoryInspectorShowsFiveSegmentsWithTerminalLast() throws {
        let inspector = Inspector()
        defer { inspector.close() }

        #expect(try inspector.segments() == ["Readiness", "Policy", "Ledger", "Process", "Terminal"])
    }

    @Test func selectingTerminalRunsTheConfiguredInteractiveLoginShellAndShowsTypedCommandOutput() async throws {
        let fixture = try ShellFixture()
        defer { fixture.cleanup() }
        let inspector = Inspector(terminal: fixture.session)
        defer { inspector.close() }

        try inspector.select("Terminal")
        try await eventually("The terminal keyboard surface appears", timeout: Self.shellTimeout) {
            inspector.keyboardView != nil
        }
        try await eventually("The executable supplied in SHELL launches", timeout: Self.shellTimeout) {
            fixture.pids(in: "configured-launches").count == 1
        }
        try await fixture.waitForShell()
        try inspector.type("ghprobe")
        try await fixture.waitForText("terminal47ready", "A typed command produces output from an interactive login shell with a TTY")
        try await eventually("The terminal displays the shell output", timeout: Self.shellTimeout) {
            RenderedUI.shows("terminal47ready", in: try inspector.renderedText())
        }
    }

    @Test func absentShellEnvironmentStartsBinZshAsAnInteractiveLoginShell() async throws {
        let fixture = try ShellFixture(configuredShell: false)
        defer { fixture.cleanup() }
        try fixture.session.start()
        try await fixture.waitForShell("With no SHELL, the fallback terminal displays its shell prompt")
        let pid = try #require(fixture.pids(in: "shell-starts").first)
        var executable = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let count = proc_pidpath(pid, &executable, UInt32(executable.count))
        try #require(count > 0, "The fallback shell must still be running")
        #expect(String(decoding: executable.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) == "/bin/zsh")

        try fixture.send("[[ -o login && -o interactive ]] && echo fallback$((40+7))ready")
        try await fixture.waitForText("fallback47ready", "The fallback accepts a command in interactive login mode")
    }

    @Test func pwdPrintsTheOpenedRepositoryPathIncludingSpaces() async throws {
        let fixture = try ShellFixture()
        defer { fixture.cleanup() }
        try fixture.session.start()
        try await fixture.waitForShell("The opened repository's shell is ready to run pwd")
        try fixture.send("printf '\\nGH247_PWD='; pwd; printf 'GH247_END\\n'")

        try await eventually("pwd prints the opened repository's exact path", timeout: Self.shellTimeout) {
            let unwrapped = fixture.session.displayedText.filter { !$0.isNewline }
            return unwrapped.contains("GH247_PWD=\(fixture.repository.path)GH247_END")
        }
    }

    @Test func switchingAwayAndBackKeepsTheSameShellStateAndEarlierOutputWithoutLaunchingAnotherShell() async throws {
        let fixture = try ShellFixture()
        defer { fixture.cleanup() }
        let inspector = Inspector(terminal: fixture.session)
        defer { inspector.close() }
        try inspector.select("Terminal")
        try await fixture.waitForShell()
        try fixture.send("gh247_value=remembered; echo earlier$((40+7))output")
        try await fixture.waitForText("earlier47output", "The first command produces output before changing tabs")

        try inspector.select("Ledger")
        try await inspector.waitForLedger()
        try inspector.select("Terminal")
        try await eventually("The earlier shell output is visible again on Terminal", timeout: Self.shellTimeout) {
            RenderedUI.shows("earlier47output", in: try inspector.renderedText())
        }
        try fixture.send("printf '\\nretained=%s\\n' \"$gh247_value\"")
        try await fixture.waitForText("retained=remembered", "The original shell's non-exported variable survives the tab switch")
        #expect(fixture.pids(in: "shell-starts").count == 1, "The window must have launched only one shell")
    }

    @Test func closingTheTerminalSessionTerminatesItsShellAndDescendants() async throws {
        let fixture = try ShellFixture()
        defer { fixture.cleanup() }
        try fixture.session.start()
        try await fixture.waitForShell()
        try fixture.send("/bin/sh \"$GH247_CHILD_SCRIPT\" &")
        try await eventually("The terminal starts a child and grandchild", timeout: Self.shellTimeout) {
            fixture.pids(in: "children").count == 2
        }
        let processes = fixture.pids(in: "shell-starts") + fixture.pids(in: "children")
        try #require(Set(processes).count == 3)
        try #require(processes.allSatisfy { Darwin.kill($0, 0) == 0 }, "All fixture processes are alive before close")

        fixture.session.close()

        try await eventually("Closing the terminal session ends its shell, child and grandchild", timeout: Self.shellTimeout) {
            processes.allSatisfy { Darwin.kill($0, 0) == -1 && errno == ESRCH }
        }
    }

    private static let shellTimeout: Duration = .seconds(30)

    @MainActor
    private final class Inspector {
        private struct Content: View {
            let terminal: RepositoryTerminalSession?
            @State private var selection = RepositoryInspectorTab.readiness

            var body: some View {
                RepositoryInspectorPane(selection: $selection, terminal: terminal)
            }
        }

        private let host: NSHostingView<AnyView>
        private let window: NSWindow
        private var closed = false

        init(terminal: RepositoryTerminalSession? = nil) {
            _ = NSApplication.shared
            let size = CGSize(width: 1120, height: 360)
            host = NSHostingView(rootView: AnyView(Content(terminal: terminal)
                .environment(HarnessViewModel())
                .environment(\.colorScheme, .light)
                .frame(width: size.width, height: size.height)))
            host.frame = CGRect(origin: .zero, size: size)
            window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
        }

        func close() {
            guard !closed else { return }
            closed = true
            window.close()
        }

        func segments() throws -> [String] {
            let picker = try segmentedControl()
            return (0..<picker.segmentCount).map { picker.label(forSegment: $0) ?? "" }
        }

        func select(_ label: String) throws {
            let picker = try segmentedControl()
            picker.selectedSegment = try #require((0..<picker.segmentCount).first {
                picker.label(forSegment: $0) == label
            }, "The inspector must offer the \(label) segment")
            try #require(picker.sendAction(picker.action, to: picker.target), "The \(label) segment must be selectable")
        }

        func renderedText() throws -> String {
            try RenderedUI.text(in: RenderedUI.image(of: host)).joined(separator: "\n")
        }

        func waitForLedger() async throws {
            try await eventually("Ledger replaces the selected terminal pane", timeout: GH_247Tests.shellTimeout) {
                RenderedUI.shows("Harness activity", in: try renderedText())
            }
        }

        var keyboardView: NSView? {
            host.layoutSubtreeIfNeeded()
            return Self.find(in: host) {
                $0.accessibilityIdentifier() == "repository-terminal-input" ? $0 : nil
            }
        }

        func type(_ command: String) throws {
            let input = try #require(keyboardView)
            try #require(window.makeFirstResponder(input), "The terminal surface must accept keyboard focus")
            let keyCodes: [Character: UInt16] = ["g": 5, "h": 4, "p": 35, "r": 15, "o": 31, "b": 11, "e": 14, "\r": 36]
            for character in command + "\r" {
                let keyCode = try #require(keyCodes[character], "The probe uses unmodified US-layout keys")
                let key = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: String(character),
                    charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: keyCode))
                window.firstResponder?.keyDown(with: key)
            }
        }

        private func segmentedControl() throws -> NSSegmentedControl {
            host.layoutSubtreeIfNeeded()
            return try #require(Self.find(in: host) { $0 as? NSSegmentedControl }, "The repository inspector must show a segmented picker")
        }

        private static func find<T>(in view: NSView, matching: (NSView) -> T?) -> T? {
            if let value = matching(view) { return value }
            for subview in view.subviews {
                if let value = find(in: subview, matching: matching) { return value }
            }
            return nil
        }
    }

    @MainActor
    private struct ShellFixture {
        let root: URL
        let repository: URL
        let session: RepositoryTerminalSession

        init(configuredShell: Bool = true) throws {
            let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: "GH247 repo \(UUID())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                let repo = directory.appending(path: "repository with spaces", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: false)
                let configured = directory.appending(path: "configured shell")
                let children = directory.appending(path: "children.sh")
                let fifo = directory.appending(path: "hold-open")
                try #require(mkfifo(fifo.path, 0o600) == 0, "Create a FIFO to keep the child alive until the window closes")
                try """
                    #!/bin/sh
                    printf '%s\\n' "$$" >> "$GH247_CONFIGURED_LAUNCHES"
                    exec /bin/zsh "$@"
                    """.write(to: configured, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: configured.path)
                try """
                    printf '%s\\n' "$$" >> "$GH247_SHELL_STARTS"
                    """.write(to: directory.appending(path: ".zshenv"), atomically: true, encoding: .utf8)
                try """
                    PROMPT='GH247 prompt ready> '
                    ghprobe() {
                        [[ -o login && -o interactive && -t 0 && -t 1 ]] && echo terminal47ready
                    }

                    """.write(to: directory.appending(path: ".zshrc"), atomically: true, encoding: .utf8)
                try """
                    /bin/cat < "$GH247_FIFO" &
                    printf '%s\\n' "$$" "$!" > "$GH247_CHILDREN"
                    wait
                    """.write(to: children, atomically: true, encoding: .utf8)
                var environment = [
                    "HOME": directory.path, "ZDOTDIR": directory.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                    "TERM": "xterm-256color",
                    "GH247_CONFIGURED_LAUNCHES": directory.appending(path: "configured-launches").path,
                    "GH247_SHELL_STARTS": directory.appending(path: "shell-starts").path,
                    "GH247_CHILDREN": directory.appending(path: "children").path,
                    "GH247_CHILD_SCRIPT": children.path, "GH247_FIFO": fifo.path,
                ]
                if configuredShell { environment["SHELL"] = configured.path }
                root = directory
                repository = repo
                session = RepositoryTerminalSession(repository: repo, environment: environment)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }

        func pids(in name: String) -> [pid_t] {
            guard let contents = try? String(contentsOf: root.appending(path: name), encoding: .utf8) else {
                return []
            }
            return contents.split(whereSeparator: \.isNewline).compactMap { pid_t($0) }.filter { $0 > 1 }
        }

        func waitForShell(_ description: String = "The terminal starts an interactive shell and shows its prompt") async throws {
            try await waitForText("GH247 prompt ready>", description)
        }

        func send(_ command: String) throws {
            try session.send(command + "\r")
        }

        func waitForText(_ text: String, _ description: String) async throws {
            try await eventually(description, timeout: GH_247Tests.shellTimeout) {
                session.displayedText.contains(text)
            }
        }

        func cleanup() {
            session.close()
            for pid in Set(pids(in: "children") + pids(in: "shell-starts") + pids(in: "configured-launches"))
                where pid != getpid() && Darwin.kill(pid, 0) == 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
            try? FileManager.default.removeItem(at: root)
        }
    }
}
