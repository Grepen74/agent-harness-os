import AgentOSAdapters
import AppKit
import SwiftUI

/// Shown at launch: open a repo (or a recent one), or the simulator.
struct WelcomeView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var recent: [URL] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text("AgentOS Harness").font(.largeTitle.bold())
                Text("Agents take a ticket to a proven change in your repo.").foregroundStyle(.secondary)
            }
            HStack {
                Button { open(AppCommands.chooseRepository()) } label: {
                    Label("Open Repository…", systemImage: "folder")
                }
                .keyboardShortcut(.defaultAction)
                Button {
                    openWindow(id: AgentOSHarnessApp.simulatorID)
                    dismissWindow(id: AgentOSHarnessApp.welcomeID)
                } label: {
                    Label("Show Simulator", systemImage: "play.rectangle")
                }
            }
            if !recent.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Recent").font(.headline)
                    ForEach(recent, id: \.self) { url in
                        Button { open(url) } label: {
                            VStack(alignment: .leading) {
                                Text(url.lastPathComponent)
                                Text(url.path).font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 460, alignment: .leading)
        .onAppear {
            recent = RecentRepositories.urls
            // `-openRepository <path>` at launch (e.g. in the Xcode scheme's arguments) opens that repo.
            if let path = UserDefaults.standard.string(forKey: "openRepository") {
                open(URL(filePath: path, directoryHint: .isDirectory))
            }
        }
    }

    private func open(_ url: URL?) {
        guard let url else { return }
        openWindow(value: url)
        dismissWindow(id: AgentOSHarnessApp.welcomeID)
    }
}

/// File menu: Open Repository…, the simulator and the welcome window.
struct AppCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open Repository…") {
                if let url = Self.chooseRepository() { openWindow(value: url) }
            }
            .keyboardShortcut("o")
            Button("Show Simulator") { openWindow(id: AgentOSHarnessApp.simulatorID) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Show Welcome Window") { openWindow(id: AgentOSHarnessApp.welcomeID) }
                .keyboardShortcut("1", modifiers: [.command, .shift])
        }
    }

    @MainActor
    static func chooseRepository() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose a git repo. The harness never changes your checkout or its default branch."
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// The repos opened lately, newest first, for the welcome window.
enum RecentRepositories {
    private static let key = "recentRepositories"
    private static let limit = 8

    static var urls: [URL] {
        (UserDefaults.standard.stringArray(forKey: key) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    static func add(_ url: URL) {
        let paths = [url.path] + (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { $0 != url.path }
        UserDefaults.standard.set(Array(paths.prefix(limit)), forKey: key)
    }
}

/// File menu: export a repo's harness to another Mac, and import one exported on another Mac (the app side of
/// `agentos move export` / `agentos move import`; see "Moving to another Mac" in docs/real-repo-mode.md).
struct HarnessMoveCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(RepositoryModel.self) private var repository

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Divider()
            Button("Export Harness to Another Mac…") {
                if let repository { Task { await HarnessMoveFlow.export(repository) } }
            }
            .disabled(repository == nil || repository?.isMoving == true)
            Button("Import Harness from Another Mac…") {
                Task { await HarnessMoveFlow.importHarness(into: repository) { openWindow(value: $0) } }
            }
            .disabled(repository?.isMoving == true)
        }
    }
}

/// The panels and alerts around a move; the work itself is `HarnessMove`'s.
@MainActor
enum HarnessMoveFlow {
    static func export(_ repository: RepositoryModel) async {
        if let refusal = await repository.moveRefusal() {
            return show("Can't export the harness for \(repository.name)", refusal, style: .warning)
        }
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Export the harness for \(repository.name) to another Mac?"
        confirm.informativeText = """
            This seals this Mac's ledger for the repo: the harness here stops working on it for good. The move \
            folder carries the ledger, tickets, evidence and the harness's branches and working copies.

            On the other Mac: clone the repo, copy the folder over, then File → Import Harness from Another Mac….
            """
        confirm.addButton(withTitle: "Choose Folder…")
        confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        panel.message = "Choose where to write the move folder, e.g. a USB drive or a shared folder."
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let progress = MoveProgress("Exporting the harness for \(repository.name)…", over: NSApp.keyWindow)
        let outcome = await capturing { try await repository.exportHarness(to: parent) }
        progress.close()
        do {
            let exported = try outcome.get()
            let move = exported.moveID.prefix(8)
            if let claimedBy = exported.claimedBy {
                return show("Nothing left to export", "Move \(move) was already imported by harness \(claimedBy).")
            }
            show(exported.resumed ? "Move folder written again (move \(move))" : "Harness exported (move \(move))", """
                Move folder: \(exported.folder.path)

                On the other Mac: clone the repo (any folder), copy the move folder over, choose File → Import \
                Harness from Another Mac…, then run the baseline there. If the folder gets lost, export again: \
                the same move is written once more.
                """)
            NSWorkspace.shared.activateFileViewerSelecting([exported.folder])
        } catch {
            show("Couldn't export the harness for \(repository.name)", message(error), style: .critical)
        }
    }

    /// Imports into `focused`'s clone, or a clone the person chooses; a clone without a window opens in one.
    static func importHarness(into focused: RepositoryModel?, open: (URL) -> Void) async {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose"
        panel.message = "Choose the move folder (its name ends in .\(HarnessMove.folderExtension)) exported on the other Mac."
        guard panel.runModal() == .OK, let folder = panel.url else { return }

        var target = focused
        if let focused {
            let ask = NSAlert()
            ask.messageText = "Import into \(focused.name)?"
            ask.informativeText = "The clone at \((focused.root ?? focused.url).path) must be a clone of the repo "
                + "the harness was exported from."
            ask.addButton(withTitle: "Import Here")
            ask.addButton(withTitle: "Choose Another Clone…")
            ask.addButton(withTitle: "Cancel")
            switch ask.runModal() {
            case .alertFirstButtonReturn: break
            case .alertSecondButtonReturn: target = nil
            default: return
            }
        }
        let repository: RepositoryModel
        if let target {
            repository = target
        } else {
            guard let chosen = AppCommands.chooseRepository() else { return }
            guard case .repo(let location) = await ReadinessScanner().locate(chosen) else {
                return show("Can't import the harness", "\(chosen.path) isn't a git repo with a default branch.",
                            style: .warning)
            }
            if let existing = openWindow(for: location.root) {
                repository = existing
            } else {
                let progress = MoveProgress("Importing the harness into \(location.root.lastPathComponent)…", over: nil)
                let account = SettingsModel().settings.githubAccount
                let outcome = await capturing {
                    try await HarnessMove.importFolder(folder, into: location, by: NSUserName(), githubAccount: account)
                }
                progress.close()
                do {
                    report(try outcome.get())
                    open(location.root)
                } catch {
                    show("Couldn't import the harness", message(error), style: .critical)
                }
                return
            }
        }
        let progress = MoveProgress("Importing the harness into \(repository.name)…", over: NSApp.keyWindow)
        let outcome = await capturing { try await repository.importHarness(from: folder) }
        progress.close()
        do {
            report(try outcome.get())
        } catch {
            show("Couldn't import the harness into \(repository.name)", message(error), style: .critical)
        }
    }

    private static func openWindow(for root: URL) -> RepositoryModel? {
        HarnessLifecycle.repositories.allObjects.first { $0.root?.standardizedFileURL == root.standardizedFileURL }
    }

    private static func report(_ imported: HarnessMove.Imported) {
        let move = imported.moveID.prefix(8)
        guard !imported.resumed else {
            return show("Move \(move) is already here", "Storage: \(imported.storage.path)")
        }
        let setAside = imported.setAside.map { "\n· This Mac's earlier \($0) is kept beside it." }.joined()
        show("Harness imported (move \(move))", """
            Brought in \(imported.files) files, \(imported.refs) refs and \(imported.worktrees) working copies.\(setAside)

            Run the baseline before Run: the other Mac's baseline doesn't move.
            """)
    }

    private static func message(_ error: any Error) -> String {
        switch error {
        case let refused as HarnessMove.Refused: refused.description
        case let busy as StorageLock.Busy: busy.description
        default: "\(error)"
        }
    }

    private static func capturing<T>(_ work: () async throws -> T) async -> Result<T, any Error> {
        do { return .success(try await work()) } catch { return .failure(error) }
    }

    private static func show(_ title: String, _ text: String, style: NSAlert.Style = .informational) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }
}

/// A spinner while a move bundles or installs branches, working copies and evidence (it can take minutes): a sheet
/// over the repo's window, or a window of its own when the clone has none.
@MainActor
private final class MoveProgress {
    private let panel: NSPanel
    private weak var parent: NSWindow?

    init(_ title: String, over parent: NSWindow?) {
        let content = NSHostingView(rootView: MoveProgressView(title: title))
        content.frame.size = content.fittingSize
        panel = NSPanel(contentRect: content.frame, styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = title
        panel.contentView = content
        self.parent = parent?.attachedSheet == nil ? parent : nil
        if let parent = self.parent {
            parent.beginSheet(panel)
        } else {
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func close() {
        if let parent { parent.endSheet(panel) } else { panel.orderOut(nil) }
    }
}

private struct MoveProgressView: View {
    let title: String

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ProgressView().controlSize(.large)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                Text("Copying the ledger, evidence, branches and working copies. This can take a few minutes; "
                     + "don't quit the app.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}
