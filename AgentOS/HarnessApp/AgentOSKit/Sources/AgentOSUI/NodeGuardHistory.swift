import AgentOSCore
import SwiftUI

struct NodeGuardHistory: View {
    @Environment(HarnessViewModel.self) private var model
    let node: NodeID

    var body: some View {
        let hits = model.records(for: node).reversed().filter {
            if case .guardHitRecorded = $0.event.kind { return true }
            return false
        }
        if !hits.isEmpty {
            Text("Guard history").font(.caption.bold()).padding(.top, 4)
            ForEach(hits) { record in
                Text(record.event.kind.summary)
                    .font(.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
