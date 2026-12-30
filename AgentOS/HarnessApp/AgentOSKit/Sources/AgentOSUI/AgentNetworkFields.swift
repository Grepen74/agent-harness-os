import AgentOSCore
import SwiftUI

public struct AgentNetworkFields: View {
    @Binding private var settings: HarnessSettings
    @State private var errorMessage: String?

    public init(settings: Binding<HarnessSettings>) {
        _settings = settings
    }

    public var body: some View {
        ForEach(AgentNetworkAccess.roles, id: \.self) { role in
            HostField(label: "\(role.job) network", saved: settings.networkAccess(for: role.rawValue).hostList) {
                submit($0, for: role)
            }
        }
        .alert("Could not save network setting", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    public func submit(_ text: String, for role: AgentRole) {
        let hosts = text.split { $0 == "," || $0.isWhitespace }.map(String.init)
        do {
            settings.agents.network[role.rawValue] = try AgentNetworkAccess(validatingHosts: hosts)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private struct HostField: View {
        let label: String
        let saved: String
        let submit: (String) -> Void
        @State private var draft: String

        init(label: String, saved: String, submit: @escaping (String) -> Void) {
            self.label = label
            self.saved = saved
            self.submit = submit
            _draft = State(initialValue: saved)
        }

        var body: some View {
            TextField(label, text: $draft, prompt: Text("None"))
                .onSubmit { submit(draft) }
                .onChange(of: saved) { _, value in draft = value }
        }
    }
}
