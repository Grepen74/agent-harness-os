import SwiftUI

/// Help menu: opens the app's help window, which renders the pages in AgentOSUI's `Help` folder.
struct HelpCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("AgentOS Help") { openWindow(id: AgentOSHarnessApp.helpID) }
                .keyboardShortcut("?", modifiers: .command)
        }
    }
}
