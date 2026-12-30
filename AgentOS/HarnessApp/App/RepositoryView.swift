import AgentOSUI
import AppKit
import SwiftUI

extension View {
    func showsHarnessRejections(_ model: HarnessViewModel) -> some View {
        alert("Harness request rejected", isPresented: Binding(
            get: { model.requestRejection != nil },
            set: { if !$0 { model.requestRejection = nil } }
        )) {
            Button("OK") { model.requestRejection = nil }
        } message: {
            Text(model.requestRejection ?? "")
        }
    }
}

/// A window for one real repo: the local tracker, the work tree, and the readiness findings, effective policy
/// and ledger in tabs. Step / Run start Copilot agents once nothing blocks them.
struct RepositoryView: View {
    @State private var model: RepositoryModel
    @State private var tab = RepositoryInspectorTab.readiness
    @Environment(SettingsModel.self) private var settings

    var showProgressIndicator: Bool {
        model.showsActivity || model.view.isRunningBaseline
    }

    init(url: URL) { _model = State(initialValue: RepositoryModel(url: url)) }

    var body: some View {
        HSplitView {
            TrackerPane().frame(minWidth: 340, idealWidth: 400)
            WorkPane().frame(minWidth: 380, idealWidth: 460)
            RepositoryInspectorPane(selection: $tab, terminal: model.terminal)
                .frame(minWidth: 420, idealWidth: 520)
        }
        .environment(model.view)
        .showsHarnessRejections(model.view)
        .frame(minWidth: 1200, minHeight: 600)
        .navigationTitle(model.name)
        .navigationSubtitle(model.url.path)
        .focusedSceneValue(model)
        .task {
            RecentRepositories.add(model.url)
            model.harness = settings.settings
            await model.prepare()
        }

        .onDisappear {
            model.terminal.close()
            Task { await model.close() }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                HStack(spacing: 0) {
                    if model.canRunAfterBaseline && !model.isRunning {
                        Button { Task { await model.runBaselineThenStart() } } label: {
                            Label {
                                Text("Run baseline, then Run")
                            } icon: {
                                ZStack {
                                    Image(systemName: "arrow.trianglehead.clockwise.rotate.90")
                                    Image(systemName: "play.fill").scaleEffect(0.4)
                                }
                            }

                        }
                        .help("The baseline is missing or out of date: run it on the current commit, then run the "
                              + "reconciler continuously if it passes")
                        .disabled(model.view.isRunningBaseline || model.view.isScanning)
                    } else {
                        Toggle(isOn: Binding(get: { model.isRunning }, set: { running in
                            Task { await model.view.setRunning(running) }
                        })) {
                            Label(model.isRunning ? "Running" : "Stopped", systemImage: model.isRunning ? "pause.fill" : "play.fill")
                        }
                        .help("Run the reconciler continuously: agents pick up approved tickets")
                        .disabled(!model.canWork)
                    }
                    Button { Task { await model.step() } } label: { Label("Step", systemImage: "forward.frame") }
                        .help("Run exactly one reconciler round")
                        .disabled(!model.canWork || model.isRunning || model.isBusy)
                    ProgressView().controlSize(.small).opacity(showProgressIndicator ? 1 : 0)
                        .padding(.leading, showProgressIndicator ? 4 : 0)
                        .padding(.trailing, showProgressIndicator ? 10 : 0)
                    if !model.startBlockers.isEmpty {
                        Label("Agents blocked", systemImage: "hand.raised.fill")
                            .foregroundStyle(.orange)
                            .help("Agents can't start yet:\n" + model.startBlockers.map { "• \($0)" }.joined(separator: "\n"))
                    }
                }
                .padding(.horizontal, 12)
            }
            ToolbarItemGroup {
                HStack(spacing: 0) {
                    TextField("You", text: Binding(get: { model.view.you }, set: { model.view.you = $0 }))
                        .frame(width: 90).help("Your name as a human in the tracker")
                    Button { Task { await model.rescan() } } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                        .help("Rescan the default branch and reload its config. Agents continue with it after the current round (⌘R)")
                        .keyboardShortcut("r")
                        .disabled(model.view.isScanning)
                    Button { model.revealRepository() } label: { Label("Show repo in Finder", systemImage: "folder") }
                        .help("Show the repo in Finder")
                    Button { model.revealStorage() } label: { Label("Show harness data", systemImage: "externaldrive") }
                        .help("Show the harness's own data for this repo (outside the repo)")
                        .disabled(model.storage == nil)
                }
                .padding(.horizontal, 12)
            }
        }
    }
}
