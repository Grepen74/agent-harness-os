import AgentOSAdapters
import AgentOSTestSupport
import Foundation
import Testing

/// Programs in the repository terminal see an xterm of the pane's size, as in any other terminal app.
@Suite @MainActor
struct RepositoryTerminalEmulationTests {
    @Test func programsSeeAnXtermOfThePanesSize() async throws {
        let shell = try Shell()
        defer { shell.close() }
        shell.session.resize(columns: 97, rows: 31)
        try await shell.start()

        try shell.session.send("stty size; echo TERM=$TERM\r")

        try await shell.waitFor("31 97", "stty reports the size the pane had when the shell opened")
        try await shell.waitFor("TERM=xterm-256color", "The shell is told it runs in an xterm, whatever TERM was before")
    }

    @Test func aRunningProgramIsToldWhenThePaneIsResized() async throws {
        let shell = try Shell()
        defer { shell.close() }
        try await shell.start()
        try shell.session.send("echo running-$((1+1)); cat >/dev/null; stty size\r")
        try await shell.waitFor("running-2", "A program runs in the foreground")

        shell.session.resize(columns: 101, rows: 33)
        try shell.session.send("\u{4}")

        try await shell.waitFor("33 101", "stty reports the size the pane changed to")
    }

    @Test func droppedFilesAreMarkedAsPastedWhenTheProgramAsksForIt() async throws {
        let shell = try Shell()
        defer { shell.close() }
        try await shell.start()
        try shell.session.send("printf '\\033[?2004h'; echo paste-$((1+1))-ready; cat -v\r")
        try await shell.waitFor("paste-2-ready", "The program turns on bracketed paste")

        try shell.session.drop(fileURLs: [shell.directory.appending(path: "notes.txt")])
        try shell.session.send("\r")

        try await shell.waitFor("^[[200~", "The dropped path starts with the paste marker")
        try await shell.waitFor("notes.txt'^[[201~", "The dropped path ends with the paste marker")
    }

    @MainActor
    private struct Shell {
        let directory: URL
        let session: RepositoryTerminalSession

        init() throws {
            directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: "terminal-emulation-\(UUID())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try "PROMPT='emulation-ready> '\n".write(to: directory.appending(path: ".zshrc"), atomically: true,
                                                     encoding: .utf8)
            session = RepositoryTerminalSession(repository: directory, environment: [
                "HOME": directory.path, "ZDOTDIR": directory.path, "SHELL": "/bin/zsh", "TERM": "dumb",
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            ])
        }

        func start() async throws {
            try session.start()
            try await waitFor("emulation-ready>", "The shell shows its prompt")
        }

        func waitFor(_ text: String, _ description: String) async throws {
            try await eventually(description, timeout: .seconds(30)) { session.displayedText.contains(text) }
        }

        func close() {
            session.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
