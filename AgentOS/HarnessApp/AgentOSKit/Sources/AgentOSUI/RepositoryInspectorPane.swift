import AgentOSCore
import SwiftUI

public enum RepositoryInspectorTab: String, CaseIterable, Identifiable {
    case readiness = "Readiness", policy = "Policy", ledger = "Ledger", process = "Process"
    case terminal = "Terminal"
    public var id: String { rawValue }
}

/// The real repository's shared inspector.
public struct RepositoryInspectorPane: View {
    @Binding private var selection: RepositoryInspectorTab
    private let terminal: (any RepositoryTerminal)?
    @State private var terminalStarted = false
    @State private var terminalFailure: String?
    @State private var paneSize: CGSize?
    @State private var pickerHeight: CGFloat?

    public init(selection: Binding<RepositoryInspectorTab>, terminal: (any RepositoryTerminal)? = nil) {
        _selection = selection
        self.terminal = terminal
    }

    public var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: Binding(get: { selection }, set: select)) {
                ForEach(RepositoryInspectorTab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                pickerHeight = $0
                startTerminal(for: selection)
            }
            switch selection {
            case .readiness: FindingsPane()
            case .policy: PolicyPane()
            case .ledger: LedgerPane()
            case .process: ProcessPane()
            case .terminal:
                if let terminal {
                    RepositoryTerminalPane(terminal: terminal, startFailure: terminalFailure)
                } else {
                    ContentUnavailableView("Terminal unavailable", systemImage: "terminal")
                }
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: {
            paneSize = $0
            startTerminal(for: selection)
        }
        .onChange(of: selection, initial: true) { _, tab in
            startTerminal(for: tab)
        }
    }

    private func select(_ tab: RepositoryInspectorTab) {
        startTerminal(for: tab)
        selection = tab
    }

    private func startTerminal(for tab: RepositoryInspectorTab) {
        guard tab == .terminal else {
            terminalFailure = nil
            return
        }
        guard let terminal, !terminalStarted, terminalFailure == nil else { return }
        // The shell opens at the size its pane will have; it starts once the inspector has been laid out.
        guard let paneSize, let pickerHeight else { return }
        let size = CGSize(width: paneSize.width - RepositoryTerminalPane.leadingInset,
                          height: paneSize.height - pickerHeight)
        guard size.width > 0, size.height > 0 else { return }
        RepositoryTerminalView.prepare(terminal, for: size)
        do {
            try terminal.start()
            terminalStarted = true
        } catch {
            terminalFailure = "Could not open the repository shell: \(error.localizedDescription)"
        }
    }
}
