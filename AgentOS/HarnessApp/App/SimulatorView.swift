import AgentOSCore
import AgentOSUI
import SwiftUI

/// The simulator: a harness on a generated sample repo, with scripted or real agents.
struct SimulatorView: View {
    private enum Inspector: String, CaseIterable {
        case ledger = "Ledger", readiness = "Readiness", baseline = "Baseline"
    }

    @Environment(SimulatorModel.self) private var model
    @State private var inspector = Inspector.ledger

    var body: some View {
        HSplitView {
            TrackerPane().frame(minWidth: 340, idealWidth: 400)
            VSplitView {
                WorkPane().frame(minHeight: 420)
                ExternalSystemView().frame(minHeight: 120)
            }
            .frame(minWidth: 380, idealWidth: 460)
            VStack(spacing: 0) {
                Picker("Simulator inspector", selection: $inspector) {
                    ForEach(Inspector.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
                switch inspector {
                case .ledger: LedgerPane()
                case .readiness: FindingsPane()
                case .baseline: PolicyPane(showsRepoConfig: false)
                }
            }
            .frame(minWidth: 340, idealWidth: 420)
        }
        .showsHarnessRejections(model.view)
        .toolbar { SimulatorToolbar() }
    }
}

struct SimulatorToolbar: ToolbarContent {
    @Environment(SimulatorModel.self) private var model

    var body: some ToolbarContent {
        @Bindable var model = model
        @Bindable var view = model.view
        ToolbarItemGroup(placement: .navigation) {
            HStack(spacing: 16) {
                Toggle(isOn: Binding(get: { model.isRunning }, set: { running in
                    Task { await view.setRunning(running) }
                })) {
                    Label(model.isRunning ? "Running" : "Stopped", systemImage: model.isRunning ? "pause.fill" : "play.fill")
                }
                .help("Run the reconciler continuously (one round per second)")
                Button { Task { await model.step() } } label: { Label("Step", systemImage: "forward.frame") }
                    .help("Run exactly one reconciler round")
                    .disabled(model.isRunning || model.isBusy)
                // Always in the layout, only visible for slow rounds: avoids the toolbar jumping every second.
                ProgressView().controlSize(.small).opacity(model.showsActivity ? 1 : 0)
            }
        }
        ToolbarItemGroup {
            HStack(spacing: 16) {
                TextField("You", text: $view.you).frame(width: 90).help("Your name as a human in the tracker")
                Picker("Agents", selection: $model.agentMode) {
                    ForEach(SimulatorModel.AgentMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .frame(width: 180)
                Menu {
                    Button("Load demo tickets") { Task { await model.loadDemo() } }
                    Button("Add contradicting ticket (Fahrenheit)") { Task { await model.loadConflictingTicket() } }
                    Button("Restart harness (reload from ledger)") { Task { await model.restartHarness() } }
                    Button("Open workspace in Finder") { model.openWorkspace() }
                    Divider()
                    Button("Reset everything", role: .destructive) { Task { await model.reset() } }
                } label: { Label("Simulation", systemImage: "gearshape") }
            }
        }
    }
}
