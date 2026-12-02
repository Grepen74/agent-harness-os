import AgentOSCore
import SwiftUI

public struct PipelinePicker: View {
    @Binding private var settings: HarnessSettings

    public init(settings: Binding<HarnessSettings>) {
        _settings = settings
    }

    public var body: some View {
        Picker("Pipeline", selection: $settings.pipeline) {
            ForEach(LeafPipeline.allCases, id: \.self) { pipeline in
                Text(pipeline.rawValue).tag(pipeline)
            }
        }
        .help("A repo may require relay, but only the harness can allow single-owner.")
    }
}
